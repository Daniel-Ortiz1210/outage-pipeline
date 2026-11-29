# Design decisions

Each entry: the choice, one alternative rejected, and why. Numbers 1-8 answer the
challenge's questions; 9 onwards are decisions of our own that shaped the solution.

## 1. Orchestration or choreography

**Choice:** orchestration with one Step Functions Standard state machine per tenant
(Init → Map over the three routes → Transform → Publish), each stage its own Lambda.

**Rejected:** choreography (extract writes to S3 → S3 event / SQS → transform → …).

**Why:** the Operator stories (US05) need "which step failed and why" and a safe re-run.
A state machine gives one execution per run with the full history, per-step `Retry` (only
for transient errors) and `Catch` (DLQ + FAILED event), and a single place that knows the
run is complete, which is what the completion event needs. With choreography, the state of
a run is spread across queues and logs, and "all three routes are done" becomes a
coordination problem we would have to build. Stages stay decoupled: they only share
`run_id` and the raw prefix, and the transform never calls EIA, so it can be re-run alone.
Standard over Express: runs take minutes, and we want exactly-once task semantics and
90 days of visual history.

## 2. Services per part, alternatives, and the limits designed around

| Part | Choice | Rejected | Why / limit designed around |
|---|---|---|---|
| Compute | Lambda, Python 3.13, arm64 | Fargate tasks | Runs are short and bursty; no image to build. **15 min limit:** extract 300 s timeout (3 attempts × ~60 s CDN timeouts per page), transform 600 s. **Memory:** transform holds a run in 1 GB, so backfills go in ≤ 1-year windows. **Payload (256 KB Step Functions state):** only counts travel between steps; data stays in S3. |
| Orchestration | Step Functions Standard | Express workflows | Express has no redrive/visual history and at-least-once semantics. |
| Events | EventBridge custom bus + SQS DLQ | SNS topic as the bus | Content-based filtering by `detail.version`/`status`, many independent subscribers, schema evolution. SNS only for human alerts. |
| Scheduling | EventBridge Scheduler | EventBridge cron rule | Native retry policy and DLQ on the schedule itself, time zones. |
| Storage | S3, raw (JSON pages, immutable) + curated (Iceberg on Parquet) | Plain Parquet files | Iceberg gives `MERGE` on the natural key (idempotent replays) and schema/partition evolution; plain Parquet would need custom upsert logic. |
| Catalog / query | Glue Data Catalog + Athena engine v3 | Redshift Serverless | Pay per query (~US$0 at this size), no cluster; Athena workgroups give per-persona results and a bytes-scanned guardrail. |
| Secrets | Secrets Manager (empty container in Terraform, value loaded out of band) | SSM Parameter Store SecureString | Either works; Secrets Manager has rotation hooks and resource policies if the key ever needs them. US$0.40/month. |

## 3. Natural keys and idempotent re-runs

| Grain | Natural key | Table |
|---|---|---|
| national | `period` | `national_outages`, `fleet_offline_share` |
| facility | `period, facility_id` | `facility_outages` |
| generator | `period, facility_id, generator_id` | `generator_outages` |

The transform `MERGE`s staging into each table `ON` the natural key: a matching row is
updated **only if a value changed** (`IS DISTINCT FROM`), otherwise inserted. Replaying a
run, or a window that overlaps a previous one, therefore never creates a second row per
key, and unchanged rows keep the `_run_id` of the run that last really changed them
(verified live: [04-transform-live.txt](evidence/04-transform-live.txt)). Raw is also
idempotent per run: pages are written with `If-None-Match: *`; a retry with identical bytes
is accepted (SHA-256 checksum), different bytes fail with `RawConflictError`.
`facility_id`/`generator_id` stay strings: EIA codes are not guaranteed numeric.

## 4. Tenant isolation model

**Built:** two tenants (`acme-dev`, `globex-prod`) in one AWS account. Each tenant has its
own Terraform state, KMS key, buckets, Glue database, Athena workgroups, Lambdas, state
machine, bus, queues, roles and budget. Every IAM Allow names only that tenant's ARNs, so
cross-tenant access is an implicit deny; the per-tenant KMS key policy is a second wall.
Proven in both directions by `scripts/prove_denials.sh`.

**Rejected for the challenge:** one AWS account per tenant (AWS Organizations).

**Why / production:** separate accounts are the stronger boundary (blast radius, quotas,
billing, no shared IAM namespace) and what we would do in production. They need an
Organization and cross-account roles we can't create in a single test account. The
provider already takes an optional `assume_role_arn` per tenant tfvars, so moving a tenant
into its own account (BYOC) is a configuration change, not a code change.

## 5. How the EIA key reaches the running code

1. Terraform creates only the **secret container** (`aws_secretsmanager_secret`, encrypted
   with the tenant key). There is no `aws_secretsmanager_secret_version`, so the value is
   never in Terraform config, state or plan output.
2. The value is loaded out of band: `make put-secret TENANT=<dep>` reads it from the
   git-ignored `.env` and pipes it to `put-secret-value` over **stdin** (not in argv, shell
   history or CI). CI never touches it.
3. At runtime the extract Lambda reads it with `GetSecretValue` (its role may read only that
   secret, and decrypt only via Secrets Manager), cached 5 minutes, and sends it in the
   `X-Api-Key` header, never in a URL, so it can't leak through logged URLs or exceptions.
   The function configuration holds only the secret's ARN.

**Rejected:** `TF_VAR_eia_api_key` + `aws_secretsmanager_secret_version`: the value would
be stored in plain text in the Terraform state.

## 6. How the Viewer restriction is enforced, and every path checked

The Viewer may read `national_outages` and `fleet_offline_share` only. Enforced in IAM on
every layer a query or a read touches:
- **Query engine:** Viewer can only use its own workgroup; Glue `GetTable` is allowed on the
  two tables only and explicitly denied on facility/generator. Athena then reports
  `TABLE_NOT_FOUND`: the Viewer can't even confirm the tables exist.
- **Object storage:** `s3:GetObject`/`ListBucket` allowed only on the two tables' Iceberg
  prefixes; explicit Deny on the facility/generator prefixes, raw, staging and quarantine.
- **Query results:** own results prefix only; other personas' results denied (they can
  contain detail data).
- **Operational paths:** explicit Deny on logs, Step Functions, SQS and Lambda.

Paths checked live (`scripts/prove_denials.sh`): SELECT on each table, a JOIN of national
with facility, querying through the analyst workgroup, Glue `GetTable`, direct S3 get of a
facility Parquet file, S3 list of the generator prefix, raw, the analyst's query results,
CloudWatch Logs, Step Functions history, and the other tenant through Athena and S3.

**Rejected:** Lake Formation column/row permissions. Stronger and finer-grained, but it
changes how every principal accesses the catalog, and table-level separation is all US04
needs; it is the natural next step for column- or row-level rules.

## 7. How state is split, and the blast radius of a bad apply

One state file per layer and per tenant, all in one versioned S3 bucket with S3-native
locking (`use_lockfile`, no DynamoDB):
`bootstrap/` · `shared/` · `tenants/acme-dev/` · `tenants/globex-prod/`.

A bad apply touches one tenant only; the shared layer (account trail) and the bootstrap
(state bucket, OIDC) change rarely and separately. All tenants share **one** root
(`deploy/`) selected by `tenants/<name>.tfvars`, with a separate `TF_DATA_DIR` per tenant so
switching `TENANT` can never apply against another tenant's initialised backend. A
corrupted state is recoverable from the bucket's version history.

**Rejected:** one state for all tenants (one bad apply or lock blocks everyone), and a
copied root folder per tenant (code drift between tenants; US02 asks for configuration only).

## 8. Partitioning of the curated tables

**Choice:** no partitioning.

**Rejected:** Iceberg hidden partitioning by `year(period)` (or by day).

**Why:** the full history (2007 to today, all three grains) is about 100 MB. Partitioning it
would mostly produce small files and more metadata, slowing queries down; full scans cost
fractions of a cent and every workgroup caps scans at 1 GiB. Iceberg supports partition
evolution (`ALTER TABLE … ADD PARTITION FIELD year(period)`) without rewriting existing
data, so this can be revisited when a tenant's volume justifies it.

## 9. Raw-zone immutability: conditional writes, not Object Lock

**Choice:** `PutObject` with `If-None-Match: *`, versioning, and no `s3:DeleteObject` on the
extract role.

**Rejected:** S3 Object Lock (compliance/governance mode).

**Why:** Object Lock would make `terraform destroy` impossible for the retention period,
and the gate requires a clean destroy. Conditional writes make "never overwritten" a
property of every write, and the role simply cannot delete.

## 10. Reconciliation is route-aware

The facility route's `response.total` reports the generator count (e.g. 93 instead of 54
for one day) while its rows are complete (capacity adds up to the national figure). A
literal "stored == reported" check would fail every run. We always record both numbers;
national and generator must match exactly; facility must have no duplicate keys and no
more rows than reported. Pagination stops on a short or empty page, never on `total`.
Details: [eia-api.md](eia-api.md).

## 11. Failure handling: fail fast on what retrying can't fix; explicit replays

Retries (backoff + full jitter) only for transient errors: EIA 5xx/timeouts, throttling,
Iceberg commit conflicts, Lambda service errors. Bad credentials, reconciliation, input and
data-quality errors fail immediately, go to the DLQ and alert. Exception class names are
the contract with Step Functions' `Retry`/`Catch` and with the Operator.

Replays are explicit (`replay_dlq.py --action replay`): a transform/publish failure starts
a run with `{run_id, resume_from: "transform"}`, which re-runs the transform of the same
run from raw without calling EIA; an extract failure restarts. **Rejected:** Step Functions
native redrive: with every failure caught into a final Fail state, redrive resumes at that
Fail state and fails again (found in the failure drill, [07-failure-drill.txt](evidence/07-failure-drill.txt)).

## 12. No VPC

The functions call only the public EIA API and AWS service endpoints. A VPC would need a
NAT gateway (~US$32/month, six times the budget) or a set of interface endpoints, to
protect traffic that is already TLS to public endpoints for public data. Rejected.
