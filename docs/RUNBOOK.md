# Outage Pipeline — Operator Runbook

For whoever is on call for a tenant deployment (`<dep>` = `acme-dev`, `globex-prod`, …).
Assume the **operator** role (README → "Assuming a persona"): it can run, inspect and
replay pipeline runs, read alarms, logs and the DLQ, and **cannot read data**.

Every alert email names the section of this runbook to open.

| You received | Section |
|---|---|
| "Pipeline run FAILED at step '…' with …" (seconds after the failure) | [A run failed](#a-run-failed) |
| Alarm `op-<dep>-run-failed` | [A run failed](#a-run-failed) |
| Alarm `op-<dep>-dlq-not-empty` | [Messages in the DLQ](#messages-in-the-dlq) |
| Alarm `op-<dep>-no-successful-run-26h` | [Data is stale](#data-is-stale) |
| Alarm `op-<dep>-rows-quarantined` | [Rows in quarantine](#rows-in-quarantine) |
| Budget email (80% actual / 100% forecast) | [Cost alert](#cost-alert) |

Dashboard: CloudWatch → Dashboards → `op-<dep>`.

**"OK" emails are not incidents.** Alarms also notify when they *return* to OK. Right after a
fresh deploy, each alarm starts in `INSUFFICIENT_DATA`, and CloudWatch emails once when it
first reaches OK (for `no-successful-run-26h`, after the first successful run). Expect one
such email per alarm after every new deployment; only subjects with **ALARM** need action.

---

## A run failed

1. **Read the alert.** It contains the `run_id`, the failed step (`extract`, `transform`,
   `publish`) and the error type. The DLQ holds the same information:
   ```bash
   uv run python scripts/replay_dlq.py <dep>
   ```
2. **Find the cause by error type:**

   | Error | Meaning | Fix before replaying |
   |---|---|---|
   | `EiaAuthError` | EIA rejected the API key (revoked, rotated, typo) | Load a valid key: `make put-secret TENANT=<dep>` (key from `.env`). Wait 5 min: the Lambda caches the secret for 300 s. |
   | `EiaThrottled` | EIA rate limit with a long `Retry-After` (seen: ~17 h on `DEMO_KEY`) | Wait it out; check no other system shares the key. Next scheduled run usually recovers. |
   | `EiaUpstreamError` | EIA 5xx / CDN timeout (HTML 504s) after all retries | Usually transient. Check https://www.eia.gov/opendata/ status; replay later. |
   | `ReconciliationError` | Rows stored ≠ rows the API reported (route-aware rule) | Read the manifest: `s3://op-<dep>-raw-…/route=<r>/run_id=<id>/_manifest.json`. Usually the API changed data mid-pagination → restart (new run_id). Persistent → investigate (an engineer, not the operator: raw needs data access). |
   | `RawConflictError` | A retried extract got different bytes for an existing raw page | Raw is immutable: **restart** (new run_id). |
   | `ExtractInputError` / `TransformInputError` | Bad start/end/run_id in the trigger input | Nothing to replay: fix the input and trigger again; `--action discard` the message. |
   | `DataQualityError` | > 5% of a route's rows invalid; **curated untouched** | Engineer inspects `quarantine/<route>/run_id=<id>/rows.jsonl`. Replay once EIA fixes the data or the rule is changed. |
   | `RawNotReconciledError` | Transform found no reconciled manifest for the run | The extract didn't finish: **restart**. |
   | `AthenaQueryError` | A MERGE failed (schema/SQL) | Engineer: check the query id in the transform logs. Not transient. |
   | `AthenaTransientError` | Iceberg commit conflict (concurrent writers) | Already retried 3×. **Replay** (resumes at transform). |

3. **Replay** (see below), then confirm the run succeeded and the alarm returns to OK.

Logs, by `run_id`: CloudWatch Logs Insights on `/aws/lambda/op-<dep>-extract` and
`/aws/lambda/op-<dep>-transform`:
```
fields @timestamp, level, message, route, rows_stored, error
| filter run_id = "<run_id>" | sort @timestamp
```
Execution history: Step Functions → `op-<dep>-pipeline` → the execution named `<run_id>`.

## Messages in the DLQ

Each message is a failed run (from the state machine) or a schedule that could not
start one (from EventBridge Scheduler). Messages live 14 days.

```bash
uv run python scripts/replay_dlq.py <dep>                                  # list (consumes nothing)
uv run python scripts/replay_dlq.py <dep> --action replay  --run-id <id>   # right replay for the failed step
uv run python scripts/replay_dlq.py <dep> --action restart --run-id <id>   # always a new run, same input
uv run python scripts/replay_dlq.py <dep> --action discard --run-id <id>   # not worth replaying
```

- **replay** picks the replay for where the run failed:
  - failed at `transform` or `publish`: the raw data is complete, so it starts a run with
    `{"run_id": <id>, "resume_from": "transform"}`. That run goes straight to the
    transform for the **same run_id**, from raw, **without calling EIA**.
  - failed at `extract`: the raw data is incomplete, so it restarts (new run_id).
- **restart** always starts a new execution (new `run_id`) with the original input.
- Why not Step Functions' native *redrive*: every step's failures are caught (DLQ,
  FAILED event, Fail state), so the state that "failed" is the final Fail state and a
  redrive would only re-enter it. Found during the failure drill; see NOTES.md.
- A message is deleted only after Step Functions accepted the replay.
- SQS delivery is at-least-once: a duplicate copy of a message can show up later.
  **List again** before declaring the DLQ empty.

Replaying is safe: the curated MERGE is keyed on the natural key, so replaying a run or
an overlapping window never duplicates rows.

## Data is stale

No successful run in 26 hours. The other alarms catch failures; this one catches
"nothing ran".

1. Did runs start at all? Step Functions → `op-<dep>-pipeline` → executions.
2. None: check the schedule is `ENABLED` (`aws scheduler get-schedule --name op-<dep>-daily`)
   and look for Scheduler messages in the DLQ (role or target problems land there).
3. Runs started and failed: go to [A run failed](#a-run-failed).
4. Trigger a run on demand to recover now:
   ```bash
   make trigger TENANT=<dep>                    # default window: last 7 days
   make trigger TENANT=<dep> START=2026-11-01 END=2026-11-28   # catch up a longer gap
   ```

## Rows in quarantine

The transform skipped invalid rows (missing key, missing capacity/outage, negative
values, outage > capacity…) but stayed under the 5% failure threshold, so the run
succeeded without them. An engineer with data access reads
`s3://op-<dep>-curated-…/quarantine/<route>/run_id=<id>/rows.jsonl` (each line has the
reason). Quarantined rows expire after 90 days.

## Cost alert

The budget `op-<dep>-monthly` filters on the `tenant` cost-allocation tag. Check
Cost Explorer grouped by service with the same filter. Usual suspects: Athena queries
scanning more than expected (every workgroup cancels queries above 1 GiB), a backfill
loop, or CloudWatch Logs volume. Pausing a tenant without destroying it:
set `schedule_enabled = false` in its tfvars and apply.

## Routine operations

| Task | Command |
|---|---|
| On-demand refresh | `make trigger TENANT=<dep>` |
| Backfill a period | `make trigger TENANT=<dep> START=YYYY-MM-DD END=YYYY-MM-DD` (keep windows to ~1 year: the transform holds a run in memory) |
| Rotate the EIA key | Put the new key in `.env`, `make put-secret TENANT=<dep>`; takes effect within 5 min, no deploy |
| Check health | Dashboard `op-<dep>`; `aws cloudwatch describe-alarms --alarm-name-prefix op-<dep>-` |
