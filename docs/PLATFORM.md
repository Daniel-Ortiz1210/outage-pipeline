# Platform notes

One page: what was added beyond the brief, what was left out, and what we would build
next to roll this out to many real tenants.

## Stories we added

| Story | Built as |
|---|---|
| As an **Operator**, I want to replay a failed run with one command, without calling the API again when the data is already in raw. | `replay_dlq.py --action replay`: resumes at the transform for the same `run_id`, or restarts if extraction failed |
| As an **Analyst**, I want bad source rows kept out of my tables but not silently lost. | Quarantine with the reason per row, a run that fails above 5% before touching curated, and an alarm |
| As a **consuming system**, I want a stable, versioned contract for run results. | `outage.run.completed` v1 as a JSON Schema, with a sample subscriber that pins the version |
| As a **security reviewer**, I want proof, not claims, of who can reach what. | `prove_denials.sh` (39 paths per tenant) and `prove_ci_roles.sh`, run against the live account |
| As **security**, I want CI unable to read data or the API key, even if a workflow is compromised. | Plan role: read-only with Denies on the data plane. Apply role: Denies on the secret, IAM users and keys, its own trust, and the state bucket |
| As a **Platform Engineer**, I want to tear an account down completely and rebuild it from the README. | `bootstrap/destroy.sh`, plus a verified destroy (account audit) and redeploy |

## Left out, and why

- **One AWS account per tenant (BYOC)**: needs an AWS Organization. The code is ready
  (`assume_role_arn` per tenant); the test runs in one account.
- **Column- and row-level permissions, and SSO for personas**: table-level separation meets
  US04; Lake Formation and IAM Identity Center are the next step.
- **Secret rotation**: EIA has no API to rotate keys; manual rotation takes effect in 5 minutes.
- **Watermark-based incremental loads**: a trailing 7-day window re-read through an
  idempotent MERGE is simpler and also picks up EIA's late revisions. Backfills use start/end.
- **Run-metadata store, `terraform test`, scheduled drift detection, ephemeral PR
  environments, versioned Lambda releases, Iceberg compaction**: real but not needed at
  ~100 MB and two tenants, so the week went to verification instead.

## Next, for a real multi-tenant rollout (in order)

1. **Account per tenant.** AWS Organizations with an account vending process. A deploy role
   in each tenant account, assumed by the central CI role. SCPs for the guardrails that
   are explicit Denies today (CloudTrail stays on, no IAM users or access keys, approved
   regions only).
2. **Fleet delivery.** Version the tenant module with git tags, and pin each tenant to a
   version. A CI matrix generated from `deploy/tenants/` rolls out in waves (canary tenant
   first, then the rest), with a nightly `plan` per tenant that alerts on drift.
3. **Identity.** IAM Identity Center permission sets for Analyst, Viewer and Operator,
   mapped to the customer's IdP. Lake Formation for column and row rules (e.g. a Viewer
   limited to some regions).
4. **Operations at scale.** A run-metadata table (status, counts, duration, watermark) the
   Operator can query across tenants. A freshness SLO per tenant on a fleet dashboard.
   Lambda aliases for one-step rollback. A weekly Iceberg `OPTIMIZE`/`VACUUM`.
5. **Cost per tenant.** Cost-allocation tags are already on every resource. Add budget
   actions (e.g. pause the schedule) and the Cost and Usage Report per tenant.
6. **Data contracts.** Schema-change tests that run against registered event consumers
   before releasing v2 of the event, and a source-schema check that fails fast when EIA
   adds or renames fields.
