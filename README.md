# Outage Pipeline

[![ci-cd](https://github.com/Daniel-Ortiz1210/outage-pipeline/actions/workflows/ci-cd.yml/badge.svg?branch=main)](https://github.com/Daniel-Ortiz1210/outage-pipeline/actions/workflows/ci-cd.yml)

Keeps U.S. nuclear outage data from the [EIA Open Data API v2](https://www.eia.gov/opendata/)
current inside a tenant's own AWS account, and makes it queryable with SQL (Athena) with
per-persona access control. One Terraform module per tenant, deployed from configuration
alone; one daily run (or on demand) extracts the three outage routes, lands them raw and
immutable, merges them into curated Iceberg tables and announces the result as an event.

- Design decisions: [docs/DECISIONS.md](docs/DECISIONS.md)
- Operating it: [docs/RUNBOOK.md](docs/RUNBOOK.md)
- How it was built, what went wrong, how it was verified: [docs/NOTES.md](docs/NOTES.md)
- What the EIA API actually does (and its bugs): [docs/eia-api.md](docs/eia-api.md)
- Completion event contract: [docs/events/run-completed.v1.json](docs/events/run-completed.v1.json)
- Stories added, left out, and next steps for a real rollout: [docs/PLATFORM.md](docs/PLATFORM.md)

## Architecture

```mermaid
flowchart LR
  subgraph trig[Triggers]
    SCH[EventBridge Scheduler<br/>daily 06:00 UTC]
    OPR[Operator<br/>make trigger]
  end
  subgraph sfn["Step Functions: op-&lt;tenant&gt;-&lt;env&gt;-pipeline"]
    INIT[Init<br/>run_id + window] --> MAP[Map: extract<br/>us / facility / generator]
    MAP --> TR[Transform]
    TR --> PUB[Publish<br/>outage.run.completed]
  end
  SCH --> INIT
  OPR --> INIT
  SEC[(Secrets Manager<br/>EIA key)] -.read at runtime.-> MAP
  MAP <-->|HTTPS, paginated| EIA[(EIA API v2)]
  MAP -->|conditional writes| RAW[(S3 raw<br/>immutable pages)]
  RAW --> TR
  TR -->|staging + Athena MERGE| CUR[(S3 curated<br/>Iceberg / Parquet)]
  GLUE[[Glue Data Catalog<br/>4 tables]] --- CUR
  PUB --> BUS{{EventBridge bus}}
  BUS --> SUBQ[sample subscriber<br/>SQS]
  BUS -->|status = FAILED| SNS[SNS alerts<br/>email]
  sfn -->|any failure| DLQ[(SQS DLQ)]
  CW[CloudWatch alarms<br/>failed run, DLQ, 26 h stale,<br/>quarantine] --> SNS
  AN[Analyst] --> WGA[Athena workgroup<br/>analyst]
  VW[Viewer] --> WGV[Athena workgroup<br/>viewer]
  WGA --> GLUE
  WGV -->|national + US09 only| GLUE
```

Everything above exists once per tenant deployment and is encrypted with that tenant's own
KMS key. Account-level pieces (management CloudTrail, account-wide S3 Block Public Access)
live in `shared/`; the Terraform state bucket, GitHub OIDC provider and CI roles in `bootstrap/`.

**Data flow of one run** (`run_id` = execution name):
1. **Init** fixes one window for all routes: input `start`/`end` (backfill), or the last 7
   days (EIA publishes with a 1-2 day lag and revises recent days).
2. **Extract** (Lambda, one per route, in parallel) pages through the API, stores every page
   byte-for-byte under `raw/route=<r>/run_id=<id>/` with `If-None-Match: *` (never
   overwritten), and **reconciles** rows stored against the API's reported total
   (route-aware: the facility route's total is wrong, see [eia-api.md](docs/eia-api.md)).
3. **Transform** (Lambda) refuses unreconciled raw, types and validates rows (invalid ones go
   to quarantine; > 5% fails the run before touching curated), dedupes on the natural key,
   and `MERGE`s into Iceberg tables through Athena. Replays never duplicate rows.
4. **Publish** emits `outage.run.completed` v1 (status, run_id, window, rows per route).
   Any failure instead goes to the DLQ, emits a `FAILED` event (which emails the step and
   error within seconds) and fails the execution (which trips the alarm).

**Curated tables** (database `op_<tenant>_<env>`):

| Table | Grain / natural key | Who can query |
|---|---|---|
| `national_outages` | day · `period` | analyst, viewer |
| `facility_outages` | plant per day · `period, facility_id` | analyst |
| `generator_outages` | unit per day · `period, facility_id, generator_id` | analyst |
| `fleet_offline_share` | day · `period` — US09: `outage_mw / capacity_mw` | analyst, viewer |

## Repository layout

```
bootstrap/        state bucket, GitHub OIDC provider, CI roles (bootstrap.sh / destroy.sh)
shared/           account-level: management CloudTrail, account S3 Block Public Access
modules/tenant/   everything one tenant owns (storage, KMS, catalog, Lambdas, pipeline,
                  events, personas, observability, budget)
deploy/           the single root for every tenant; deploy/tenants/<name>.tfvars selects one
src/outage_pipeline/   Lambda code: EIA client, extract, transform, EMF metrics
tests/            unit tests against recorded API responses (tests/fixtures/)
scripts/          trigger_run.sh, athena_query.sh, replay_dlq.py, setup_persona_profiles.sh,
                  setup_github.sh, prove_denials.sh, prove_ci_roles.sh, verify_foundation.sh
docs/             DECISIONS, RUNBOOK, NOTES, PLATFORM, EIA API notes, event contract, evidence/
```

## Authenticating to AWS (from zero)

Everything here (Terraform, the `make` targets, the scripts) uses **short-lived
credentials from a named AWS CLI profile**. No access keys are created or stored.

**1. Install the AWS CLI v2** (≥ 2.32, which has `aws login`) and check it:
```bash
aws --version
```

**2. Create a profile and sign in.** `aws login` opens the browser, you sign in to the AWS
console as usual (with MFA), and the CLI stores a session that renews itself in the
background until it expires:
```bash
aws login --profile outage-admin      # first time: it asks for the region, answer us-east-1
```
This writes a `[profile outage-admin]` block with a `login_session` to `~/.aws/config`.
Using IAM Identity Center instead? `aws configure sso --profile outage-admin` once, then
`aws sso login --profile outage-admin`; everything below works the same way.

**3. Check who you are:**
```bash
aws sts get-caller-identity --profile outage-admin    # prints your account and identity ARN
```

**4. Point the repo at the profile.** Put the profile in `.env` (git-ignored):
```bash
cp .env.example .env       # AWS_PROFILE=outage-admin, AWS_REGION=us-east-1
```
The `make` targets and every script in `scripts/` read `AWS_PROFILE` and `AWS_REGION` from
`.env` when they are not set in your shell (only those two lines; the EIA key in `.env` is
never loaded). A profile exported in the shell always wins, which is how persona
profiles are used (see [Assuming a persona](#assuming-a-persona)):
```bash
scripts/athena_query.sh acme-dev analyst "SELECT count(*) FROM national_outages"           # as outage-admin (.env)
AWS_PROFILE=op-acme-dev-viewer scripts/athena_query.sh acme-dev viewer "SELECT 1"          # as the viewer
```
For your own `aws` commands in a terminal, export it once per shell:
`export AWS_PROFILE=outage-admin AWS_REGION=us-east-1`.

**5. Python tools** (`scripts/replay_dlq.py`, tests) run through `uv`, which installs the
extra dependency boto3 needs to read `aws login` sessions:
```bash
uv sync
uv run python scripts/replay_dlq.py acme-dev
```

**6. When the session expires** (sessions are time-limited; you'll see the error below),
sign in again with the same command: `aws login --profile outage-admin`.

| Error | Cause | Fix |
|---|---|---|
| `Your session has expired. Please reauthenticate using 'aws login'` | the login session ran out | `aws login --profile outage-admin` |
| `Unable to locate credentials` | no profile in the shell and no `.env` | create `.env` (step 4) or `export AWS_PROFILE=outage-admin` |
| `The config profile (…) could not be found` | the name in `AWS_PROFILE`/`.env` doesn't match `~/.aws/config` | `aws configure list-profiles`, fix the name |
| make: `Could not resolve the AWS account id` | expired session or no profile (the Makefile refuses to guess) | as the two rows above |
| `MissingDependencyException … botocore[crt]` | Python run outside `uv` | `uv sync`, then `uv run python …` |
| `AccessDenied` / `TABLE_NOT_FOUND` with a persona profile | the persona isn't allowed there (by design) or the wrong workgroup | check the persona table; viewer → `viewer` workgroup |
| `ExpiredToken` on a persona profile | the 1-hour role session ended | run the command again: the CLI re-assumes the role from `outage-admin` (sign in again if that expired too) |

## Deploy from scratch

**Prerequisites:** an AWS account and an identity with admin rights that uses short-lived
credentials, set up as in [Authenticating to AWS](#authenticating-to-aws-from-zero) (no access keys); a free
EIA API key ([register](https://www.eia.gov/opendata/register.php)); `terraform` ≥ 1.10,
`aws` CLI v2, `jq`, `uv`, GNU `make`. Region: `us-east-1`.

1. **Local settings** (git-ignored):
   ```bash
   cp .env.example .env    # set AWS_PROFILE, ALERT_EMAIL and EIA_API_KEY
   ```
   The EIA key in `.env` is only ever piped to Secrets Manager over stdin. It never goes
   through Terraform, so it is never in state, plan output or CI logs.
2. **Bootstrap the account** (once): state bucket, GitHub OIDC provider and the two CI roles.
   The first run applies with local state, then moves that state into the bucket it just created.
   ```bash
   make bootstrap
   ```
3. **Account-level layer** (once):
   ```bash
   make shared-apply
   ```
4. **Each tenant** (one state file per tenant; `TENANT` = a file in `deploy/tenants/`):
   ```bash
   make plan  TENANT=acme-dev     # review
   make apply TENANT=acme-dev
   make put-secret TENANT=acme-dev
   ```
   Confirm the "AWS Notification - Subscription Confirmation" email (alerts).
5. **First run and a query:**
   ```bash
   make trigger TENANT=acme-dev                                   # waits, prints counts
   make trigger TENANT=acme-dev START=2024-01-01 END=2024-12-31  # optional backfill
   scripts/athena_query.sh acme-dev analyst "SELECT * FROM fleet_offline_share ORDER BY period DESC LIMIT 7"
   ```
6. **Verify:** a second `make plan TENANT=acme-dev` must say *No changes*;
   `scripts/verify_foundation.sh acme-dev` checks encryption, public access, tags, trails,
   secret and budget against the live account; `scripts/prove_denials.sh acme-dev globex-prod`
   proves the persona matrix.

7. **CI/CD** (optional, for a fork or a new repository): set `github_oidc_sub_prefix` in
   `bootstrap/` to your repository's OIDC subject prefix
   (`gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix`),
   `make bootstrap`, then `scripts/setup_github.sh` (environments, account id, alert email).

Cost-allocation tags (`tenant`, `environment`, `owner`) are activated by `shared/` from
`shared/terraform.tfvars`, so each tenant's budget filter counts. In a **brand-new account**
set `activate_cost_allocation_tags = false` there for the first day (AWS only accepts tag
keys it has already seen on billed resources, ~24 h), then back to `true` and `make shared-apply`.

### Add a tenant (US02)

No code is copied: create `deploy/tenants/<tenant>-<env>.tfvars` and apply it.
```hcl
tenant             = "initech"     # 2-12 lowercase letters/digits
environment        = "prod"        # dev | staging | prod
owner              = "platform-team"
monthly_budget_usd = 5
# assume_role_arn  = "arn:aws:iam::<their-account>:role/<deploy-role>"  # deploy into the tenant's own account
```
```bash
make apply TENANT=initech-prod && make put-secret TENANT=initech-prod
```

## Assuming a persona

Each tenant has three roles, assumable by identities of the account with a 1-hour STS
session. You use them through AWS CLI profiles whose `source_profile` is your admin
profile; the CLI assumes the role (and renews it) for you.

**Option A — automatic (recommended).** Signed in as in
[Authenticating to AWS](#authenticating-to-aws-from-zero), run:
```bash
scripts/setup_persona_profiles.sh --check
```
It reads the account you are signed in to (`sts get-caller-identity`) and writes
`op-<deployment>-<persona>` profiles for every deployment in `deploy/tenants/` (or only the
ones you pass: `scripts/setup_persona_profiles.sh acme-dev`). It uses `aws configure set`, so
it can be re-run safely and leaves your other profiles untouched. `--check` assumes each
role to prove it works (a tenant not deployed yet shows `CANNOT assume yet`); `--dry-run`
only prints what it would write.

**Option B — manual.** Add the profiles to `~/.aws/config` yourself (replace the account id
and deployment):
```ini
[profile op-acme-dev-analyst]
role_arn       = arn:aws:iam::<ACCOUNT_ID>:role/op-acme-dev-analyst
source_profile = outage-admin
region         = us-east-1

[profile op-acme-dev-viewer]
role_arn       = arn:aws:iam::<ACCOUNT_ID>:role/op-acme-dev-viewer
source_profile = outage-admin
region         = us-east-1

[profile op-acme-dev-operator]
role_arn       = arn:aws:iam::<ACCOUNT_ID>:role/op-acme-dev-operator
source_profile = outage-admin
region         = us-east-1
```
Then try it:
```bash
AWS_PROFILE=op-acme-dev-viewer scripts/athena_query.sh acme-dev viewer "SELECT count(*) FROM national_outages"   # works
AWS_PROFILE=op-acme-dev-viewer scripts/athena_query.sh acme-dev viewer "SELECT count(*) FROM facility_outages"   # TABLE_NOT_FOUND (denied)
AWS_PROFILE=op-acme-dev-operator scripts/trigger_run.sh acme-dev --wait                                          # works
AWS_PROFILE=op-acme-dev-operator aws s3 ls s3://op-acme-dev-curated-<ACCOUNT_ID>/                                # AccessDenied
```
(`AWS_PROFILE` exported in the shell overrides the one in `.env`.)

| Persona | Can | Cannot (explicit Deny) |
|---|---|---|
| Analyst | SQL over the 4 curated tables, own workgroup and results | raw, staging, other workgroups, the pipeline, other tenants |
| Viewer | SQL over `national_outages` and `fleet_offline_share` | facility/generator through Athena, Glue **and S3 directly**; logs, run history, queues; other tenants |
| Operator | start / inspect / replay runs, alarms, metrics, pipeline logs, DLQ | any data bucket, the tenant data key, Athena, Glue, the EIA secret |

The full matrix (39 checks per tenant, both directions) is proven against the deployed
account by `scripts/prove_denials.sh` — see [evidence](docs/evidence/06-denials-acme-dev.txt).

## Operate

| Task | Command |
|---|---|
| On-demand refresh / backfill | `make trigger TENANT=<dep> [START=… END=…]` |
| SQL | `scripts/athena_query.sh <dep> analyst "<sql>"` or the Athena console (workgroup `op-<dep>-analyst`) |
| Failed runs | `uv run python scripts/replay_dlq.py <dep> [--action replay]` |
| Health | CloudWatch dashboard `op-<dep>`; alarms `op-<dep>-*` |
| Rotate the EIA key | update `.env`, `make put-secret TENANT=<dep>` (live within 5 min, no deploy) |
| Pause a tenant | `schedule_enabled = false` in its tfvars, apply |

Alert emails name the runbook section to open: [docs/RUNBOOK.md](docs/RUNBOOK.md).

## Test

```bash
make test       # 60 unit tests (extract, transform, EIA client, metrics) on recorded responses
make validate   # terraform validate, every root
make lint       # tflint + checkov (every skip is justified inline)
uv run ruff check src tests scripts
```
The unit tests use API responses recorded from the real API (`tests/fixtures/`), including
the failures seen in practice: invalid key (403), CDN 504 with an HTML body, rate limiting.

## CI/CD

[`.github/workflows/ci-cd.yml`](.github/workflows/ci-cd.yml):

| Trigger | Jobs |
|---|---|
| pull request | **checks** (gitleaks on every commit of the PR or push, `terraform fmt`/`validate`, tflint, checkov, ruff, pytest) → **plan** per tenant with the read-only role, posted as a PR comment |
| push to `main` | **checks** → **apply `acme-dev`** (environment `dev`) → **apply `globex-prod`** after a required reviewer approves (environment `prod`) |

- **No AWS keys in GitHub.** Each job exchanges its GitHub OIDC token for 1-hour credentials.
  The trust policies match the token subject exactly, with GitHub's immutable ids:
  `repo:<owner>@<owner_id>/outage-pipeline@<repo_id>:pull_request` for `op-ci-plan`,
  `…:environment:dev` / `…:environment:prod` for `op-ci-apply`. No other repository, branch,
  fork, or re-created repository with the same name can assume them.
- **`op-ci-plan`** describes every resource (`ReadOnlyAccess`) but cannot read data: explicit
  Denies on data-bucket objects, secret values, Athena results, logs and queue messages, and
  no `kms:Decrypt` on any tenant key (never granted).
- **`op-ci-apply`** is an admin deploy role (Terraform creates IAM in every resource family)
  bounded by explicit Denies: it can never read or write the EIA key, create IAM users or
  access keys, change its own roles or the OIDC provider, touch the state bucket's policy,
  stop the account trail or change account settings.
- Every action is pinned to a commit SHA; applies use the plan computed in the same job and
  are never cancelled halfway; alert emails are a sensitive variable, never printed in plans.
- One-time setup (environments, `AWS_ACCOUNT_ID` variable, `ALERT_EMAIL` secret from `.env`):
  `scripts/setup_github.sh`. Bootstrap and `shared/` stay human-applied; CI deploys tenants.
  The CI roles trust the subject prefix in `bootstrap/` variable `github_oidc_sub_prefix`
  (Deploy from scratch, step 7).

Verified on GitHub ([evidence](docs/evidence/08-ci.txt)): a pull request ran the checks and
posted both tenants' plans (*No changes*); its merge applied `acme-dev`, then waited for the
`prod` approval and applied `globex-prod`. Also: `scripts/prove_ci_roles.sh` (trust + 33
permission checks against the live account) and the checks job locally with
[`act`](https://github.com/nektos/act) (useful when GitHub is unavailable):
```bash
# act's default event has no repository block, which gitleaks-action needs
jq -n --arg b "$(git rev-parse origin/main)" --arg a "$(git rev-parse HEAD)" \
  '{ref:"refs/heads/main",before:$b,after:$a,repository:{name:"outage-pipeline",full_name:"<owner>/outage-pipeline",owner:{login:"<owner>"}},commits:[{id:$a}],head_commit:{id:$a}}' > /tmp/push.json
# act has no artifact server: skip gitleaks' SARIF upload (the scan itself still runs and gates)
act push -e /tmp/push.json -j checks -P ubuntu-24.04=catthehacker/ubuntu:act-24.04 -s GITHUB_TOKEN="$(gh auth token)" \
  --env GITLEAKS_ENABLE_UPLOAD_ARTIFACT=false
```

## Destroy

In reverse order of creation. Buckets are created with `force_destroy` (this is a test
environment), so data goes with them.
```bash
make destroy TENANT=acme-dev
make destroy TENANT=globex-prod
make shared-destroy
make bootstrap-destroy   # optional: state bucket, OIDC provider, CI roles (refuses while another layer still manages resources)
```
KMS keys enter a 7-day pending-deletion window (not billed); a redeploy creates new keys
under the same aliases. Secrets are deleted without a recovery window, so names can be
reused immediately.

## Cost

Estimated monthly cost for **both** tenants with one daily run each (us-east-1 list prices):

| Item | Monthly |
|---|---|
| KMS: 2 customer-managed keys (US$1 each) | US$2.00 |
| Secrets Manager: 2 secrets (US$0.40 each) | US$0.80 |
| CloudWatch custom metrics: 12 EMF metrics, 10 free | US$0.60 |
| CloudWatch alarms (8, 10 free), dashboards (2, 3 free), logs (< 1 GB) | ~US$0.00 |
| CloudTrail data events (a few thousand S3 object events) | < US$0.05 |
| S3 (< 1 GB), Athena (MERGEs scan a few MB), Lambda, Step Functions, EventBridge, SQS, SNS, Glue | < US$0.10 (mostly free tier) |
| **Total** | **≈ US$3.50 / month** (≈ US$1.75 per tenant) |

The fixed cost is the KMS keys and secrets; usage cost is negligible at this data size
(the whole history is ~100 MB). Each tenant has a US$5 budget with email alerts at 80%
actual and 100% forecast, and every Athena workgroup cancels any query scanning > 1 GiB.
**Actual cost of the challenge** (Cost Explorer, usage before credits, Nov 27-30, both tenants
plus the destroy/redeploy): **≈ US$0.17** — KMS US$0.11, Secrets Manager US$0.04, S3 US$0.01,
Athena and CloudTrail < US$0.01. It was fully covered by the account's credits.

## Evidence

| What | File |
|---|---|
| Foundation checked against the live account (59 checks) | [01-foundation-verify.txt](docs/evidence/01-foundation-verify.txt) |
| Second plan: no changes (all layers) | [02-second-plan-no-changes.txt](docs/evidence/02-second-plan-no-changes.txt) |
| Extract live: pagination, reconciliation, idempotent retry, IAM | [03-extract-live.txt](docs/evidence/03-extract-live.txt) |
| Transform live: replay and overlapping window don't duplicate | [04-transform-live.txt](docs/evidence/04-transform-live.txt) |
| Orchestration: success, forced failure, DLQ, events | [05-orchestration-live.txt](docs/evidence/05-orchestration-live.txt) |
| Persona denials, both tenants | [acme-dev](docs/evidence/06-denials-acme-dev.txt) · [globex-prod](docs/evidence/06-denials-globex-prod.txt) |
| Failure drill: revoked key → alert → replay → resume | [07-failure-drill.txt](docs/evidence/07-failure-drill.txt) |
| CI/CD on GitHub: PR checks and plan comments, dev apply, prod approval gate; CI role proofs | [08-ci.txt](docs/evidence/08-ci.txt) |
| Full destroy (account audit: nothing left) and redeploy from the README, re-verified | [09-destroy-redeploy.txt](docs/evidence/09-destroy-redeploy.txt) |

## Assumptions and known limitations

- **Two tenants in one AWS account.** Isolation is IAM (every Allow names only that
  tenant's ARNs) plus a KMS key per tenant. The provider takes an optional
  `assume_role_arn` per tenant, so moving a tenant into its own account is configuration.
  For production: one account per tenant (DECISIONS #4).
- **EIA quirks are handled, not hidden:** the facility route's `total` is wrong (it reports
  the generator count), so reconciliation is route-aware; all values arrive as strings.
- **Backfills:** the transform holds one run's rows in memory (1 GB Lambda). Backfill in
  windows of up to ~1 year; the daily run reads 7 days.
- **Iceberg maintenance** (`OPTIMIZE`, `VACUUM`) is not scheduled: at ~100 MB and one small
  commit per day it isn't needed yet. Snapshots accumulate and would be expired by a weekly
  job at larger scale.
- **No VPC:** the functions only call the public EIA API and AWS endpoints; a NAT gateway
  (~US$32/month) would exceed the budget for no security gain on public data.
- **Budgets by tag** start counting from the day the cost-allocation tags are activated;
  Cost Explorer data itself lags about 24 h.
- **Alert emails** need a one-time confirmation click per recipient.
- **Every push to `main` deploys**: a docs-only merge still runs the dev apply (a no-op) and
  opens a prod approval, which can be approved or rejected. Path filters would skip those,
  at the cost of a rule to maintain.
