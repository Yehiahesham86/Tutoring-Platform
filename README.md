# Tutoring Platform CDC Pipeline on AWS

An end-to-end **change data capture (CDC) lakehouse** on AWS, built entirely with
**Terraform**. AWS DMS streams every insert, update and hard delete in an online
tutoring platform's Postgres database into S3. The events land in an append-only
**Apache Iceberg** Bronze layer. A **PySpark** job on **ECS Fargate** deduplicates
and validates them, then **MERGEs** them into Silver. **dbt-athena** builds four
business-ready Gold tables with 42 data tests. Bad rows go to a quarantine you can
query, so they never disappear silently.

`terraform apply` builds the whole platform, including the Docker images.
`terraform destroy` removes all of it. All data is fake (generated with Faker).

![Terraform](https://img.shields.io/badge/IaC-Terraform-7B42BC)
![AWS](https://img.shields.io/badge/cloud-AWS-FF9900)
![Spark](https://img.shields.io/badge/PySpark-3.5.4-E25A1C)
![Iceberg](https://img.shields.io/badge/Apache%20Iceberg-1.6.1-1E90FF)
![dbt](https://img.shields.io/badge/dbt--athena-1.11-FF694B)
![Tests](https://img.shields.io/badge/pytest-15%20passing-brightgreen)
[![Pipeline](https://github.com/Yehiahesham86/Tutoring-Platform/actions/workflows/pipeline.yml/badge.svg)](https://github.com/Yehiahesham86/Tutoring-Platform/actions/workflows/pipeline.yml)
![Power BI](https://img.shields.io/badge/BI-Power%20BI-F2C811)

> **Status (2026-12-04):** Source → Raw → Bronze → Silver → quarantine → Gold
> runs on AWS, orchestrated by Step Functions. A Power BI report (4 pages) sits on
> Gold through Athena. In the first Gold run (2026-11-26), 45 of 46 dbt nodes
> passed. The revenue reconciliation test caught 2 payments whose student was
> missing from Silver. The fix is written but has not been re-run yet. CI runs
> on every push; CD (Terraform plan + gated apply) is written but not set up.

---

## The business problem

Students book 1:1 English classes with teachers. The business wants four answers
from the data (the Gold layer):

| # | Question | Needs |
|---|---|---|
| 1 | **Teacher utilization**: completed vs. booked classes per teacher per week | booking status history |
| 2 | **Cancellation & no-show rate** by teacher and by cancel reason | cancelled bookings, which the app **hard-deletes** |
| 3 | **Net revenue per student**: purchases minus refunds | payments + refunds linked to purchases |
| 4 | **Referral funnel**: invited → trial → converted / expired | referral state changes |

Question 2 is the reason this is a CDC pipeline. A booking that is cancelled
and deleted between two daily snapshots never shows up in either of them. CDC
captures the delete event.

Source tables (Postgres schema `app`): `teachers`, `students`, `class_bookings`,
`payments`, `referrals`.

---

## Architecture
![AWS architecture](docs/architecture.png)

Solid boxes are built and running on AWS. Dashed boxes are designed but not
built yet.

```
Local Postgres 16 ──Pinggy tunnel──> DMS (full load + CDC) ──> S3 Raw (parquet)
                                                                  │ S3 event
                                                                  ▼
                                                     SQS tutoring-raw-events (+ DLQ)
EventBridge Scheduler (hourly) ──> Step Functions tutoring-pipeline-run
   1 RawToBronze     trigger Lambda drains SQS → catalog_manager → Athena INSERT → Bronze Iceberg
   2 BronzeToSilver  ECS Fargate, Spark: dedup → DQ → MERGE → Silver Iceberg / quarantine
   3 SilverToGold    ECS Fargate, dbt build (dbt-athena) → 4 Gold Iceberg tables + tests
                     ──> Athena ──> Power BI Desktop (ODBC, Import)
```

| Layer | Storage | Contents |
|---|---|---|
| **Raw** | S3, DMS parquet | Exactly what DMS writes: `Op`, `dms_ts`, source columns, `dms_change_seq` |
| **Bronze** | Iceberg (Glue DB `tutoring_bronze`) | Append-only log of every I/U/D event + `source_file`, `ingested_at` |
| **Silver** | Iceberg (Glue DB `tutoring_silver`) | One row per primary key, current state; deletes applied |
| **Quarantine** | S3 parquet + Athena tables (`tutoring_quarantine`) | Rejected rows + the names of the failed rules, run id, timestamp; expires after 30 days |
| **Gold** | Iceberg (Glue DB `tutoring_gold`), built by dbt-athena | The 4 business tables, see [Gold layer](#gold-layer) |
| **Serving** | Power BI Desktop over Athena ODBC | Data model, 18 measures, 4 report pages, see [Serving](#serving-power-bi) |

---

## Gold layer

A dbt project (`modules/trans_layer/dbt_gold/dbt/`) on top of `tutoring_silver`,
run by Step Functions as step 3 after BronzeToSilver. It runs `dbt build` in a
small Fargate task (0.25 vCPU / 0.5 GB). Models and tests run together, so a
failing test exits non-zero and the pipeline run fails (`SilverToGoldFailed`).

| Model | Grain | Logic |
|---|---|---|
| `int_class_bookings` *(ephemeral)* | booking | Silver bookings **plus** the last Bronze delete event of every booking that is gone from Silver |
| `gold_teacher_utilization_weekly` | teacher × ISO week | booked, completed, `completed / booked` |
| `gold_cancellation_rates` | teacher × week × reason | cancelled + no-show counts and rates, incl. `hard_deleted_classes` |
| `gold_net_revenue_per_student` | student | sum(purchases) − sum(refunds linked via `refund_of`) |
| `gold_referral_funnel` | referrer × invite month | invited → reached trial → converted / expired / still open |

**Why bookings need Bronze too:** the app hard-deletes some cancelled bookings.
Silver applies deletes, so those bookings are no longer in Silver. With
`REPLICA IDENTITY FULL` on the source, the delete event in Bronze still carries
the whole old row. `int_class_bookings` rebuilds those bookings from that event,
so Q1 and Q2 both count them. If they were missing, cancellation rates would
come out too low.

**Orphan payments are kept:** some payments belong to a student who isn't in
Silver, because that student's row was quarantined or isn't merged yet. Those
payments still count towards revenue. Their student gets a row with NULL
name and plan, and a `warn` test lists those student ids.

**Tests (42):** `unique` / `not_null` on every grain and on the Silver primary
keys, `relationships` to teachers and refund links, `accepted_values` on reasons
and outcomes, and rates between 0 and 1. Four singular tests check the business
logic: net revenue reconciles with Silver payments, booking counts reconcile,
the funnel is ordered (invited ≥ trial ≥ converted), and all payments use one
currency. The generic tests are written in the project itself (no `dbt deps`),
so the image needs no network access at build or run time.

**Full rebuild every run:** each Gold model is an Iceberg `table` rebuilt from
scratch on every run. That makes runs idempotent and picks up late deletes. Athena
costs about $0.0004 per run at this volume. At scale I would switch to
incremental models.

---

## Serving: Power BI

Power BI Desktop reads the 4 Gold tables (`tutoring_gold`) through the Amazon
Athena connector and an ODBC DSN (Import mode, workgroup
`tutoring-pipeline-workgroup`). The report is saved as a **Power BI Project
(PBIP)** in [`bi/`](bi/), as text files (TMDL model + PBIR report JSON), so
it can be diffed and reviewed in pull requests like the rest of the code.

- **Model:** a `Calendar` date table, a `Teachers` dimension, 5 relationships,
  and 18 measures in folders (Classes, Cancellations, Revenue, Referrals).
- **Report:** 4 pages: Overview, Teachers, Revenue, Referrals. Each has
  Year/Month slicers. A conditional colour flags teachers whose cancellation
  rate is above 20%.
- **Checked against Gold:** net revenue 17,749 = gross 22,698 − refunds 4,949;
  utilization 76.0%, cancellation rate 23.3%, referral conversion 33.1%.

| Overview | Teachers |
|---|---|
| ![Overview](bi/screenshots/1-overview.png) | ![Teachers](bi/screenshots/2-teachers.png) |
| **Revenue** | **Referrals** |
| ![Revenue](bi/screenshots/3-revenue.png) | ![Referrals](bi/screenshots/4-referrals.png) |

**Open it:** install the Amazon Athena ODBC driver, then create a DSN named
`Simba Athena` (region `us-east-1`, workgroup `tutoring-pipeline-workgroup`,
your AWS profile). Open `bi/Tutoring-Platform.pbip` and click Refresh.
Power BI Desktop is free and needs no server in AWS. The report is refreshed
by hand after a pipeline run. Per-user files (`.pbi/localSettings.json`,
`.pbi/cache.abf`) are git-ignored.

---

## Tech stack

| Area | Tools |
|---|---|
| Source | PostgreSQL 16 (logical replication), Python + Faker generator, Docker Compose |
| Ingestion | AWS DMS (full load + ongoing CDC), S3 event notifications, SQS + DLQ |
| Processing | AWS Lambda (Python, container image), Amazon Athena, **PySpark 3.5 on ECS Fargate** |
| Transformation | **dbt-core 1.11 + dbt-athena** on ECS Fargate |
| Table format | **Apache Iceberg** on S3, AWS Glue Data Catalog |
| Orchestration | AWS Step Functions, EventBridge Scheduler |
| Infrastructure | **Terraform** (one root module + 14 child modules), Amazon ECR, IAM least privilege |
| Testing | pytest on tiny DataFrames (incl. real Iceberg `MERGE INTO`), dbt data tests |
| BI | Power BI Desktop over Athena ODBC (PBIP in git) |
| CI/CD | GitHub Actions + OIDC: CI checks + read-only `terraform plan` on every push; manual CD applies the saved plan |

---

## Engineering highlights

**Correct CDC semantics**
- **Two updates to the same row in one transaction** get the same commit time.
  The job orders by `dms_ts`, then by DMS's `dms_change_seq`, so the last
  change wins.
- **Hard deletes propagate**: a delete event removes the row from Silver. The
  Gold layer still counts the deleted booking through its Bronze delete event.
- **Out-of-order safety**: MERGE only applies an event that is as new as the
  Silver row or newer, so an old batch can never overwrite newer data.

**Idempotent at every step**
- Raw → Bronze skips a file whose `source_file` is already in Bronze. It also
  checks that the INSERT wrote rows, so a 0-row load fails loudly instead of
  passing.
- Bronze → Silver reads by an **Iceberg snapshot window** stored in a control
  table, not by timestamp. Re-running a window produces the same Silver table.
- Quarantine output for a window is overwritten, never appended twice.
- Gold is a full rebuild, so re-running it gives the same tables.

**Data quality that doesn't hide bad data**
- Per-table rules are written as Spark column expressions: email format, allowed
  statuses, positive amounts, ISO currency, refund links, and a cancel reason
  only when the booking is cancelled. Each failed row carries a `dq_errors`
  array of rule names.
- When the latest event for a key is bad, Silver **keeps** the key's last good
  value. The bad event neither overwrites the row nor drops it.
- dbt tests are a second check on Gold. In the first Gold run the revenue
  reconciliation test failed and found 2 orphan payments (98.00 USD) that a
  plain join would have dropped without anyone noticing.

**Schema evolution**
- A `catalog_manager` Lambda reads the schema of each new DMS file and keeps the
  Raw Glue table in sync, so no Glue Crawler is needed. New columns are added to
  Bronze (`ALTER TABLE ADD COLUMNS`) and to Silver automatically. A changed
  column **type** stops the load on purpose.

**Cost-aware by design (~$0 when idle)**
- No always-on compute. The Spark and dbt Fargate tasks start only when new
  files arrived (about $0.005 per Spark run), then exit.
- Step Functions checks the ECS container **exit code**. `runTask.sync` reports
  any stopped task as a success, so without this check a crashed job would show
  as a green run.
- No NAT gateway: each task gets a public IP and egress on port 443 only. No
  Glue jobs, no crawlers, no EMR, no Kinesis.

---

## Design decisions and trade-offs

| Decision | Why | Trade-off |
|---|---|---|
| CDC instead of snapshots | Hard deletes and intermediate states are invisible to snapshots | More moving parts (DMS, replication slot) |
| Bronze append-only, MERGE only in Silver | Full event history for replay, audit and SCD2 | Bronze grows with every change |
| Scheduled queue drain instead of one Lambda per file | Serial Iceberg commits; nothing runs when idle | Up to 1 hour latency |
| Spark on ECS Fargate instead of EMR Serverless / Glue | The account's EMR vCPU quota is 0; same PySpark code, per-second billing | Single-node Spark (local mode): fine for this volume, not for 100× |
| Own PySpark DQ rules instead of Glue Data Quality | Row-level results, unit-testable, no Glue DPU cost | Rules maintained in code |
| Incremental read by Iceberg snapshot id | Exact, even when two loads commit out of order | Relies on Iceberg metadata |
| dbt on Fargate instead of Lambda | No 15-minute cap; dbt only waits on Athena, so the smallest task is enough | Image build in `terraform apply` |
| Gold full rebuild instead of incremental | Idempotent, picks up late deletes, cents at this volume | Cost grows with data; incremental at scale |
| Funnel "reached trial" = `referee_id` is set | Source CHECK forces it for trial/converted, and it stays set after a trial expires | Breaks if the app ever clears `referee_id` |
| Terraform only, no shell scripts | One command up, one command down, reproducible | Image builds make the first `apply` slow |

**At 100× scale I would change:** replace DMS with MSK or Kinesis streaming,
run Spark on EMR or Glue with real executors, partition the Silver tables, add
Iceberg compaction and snapshot expiry jobs, switch Gold to incremental dbt
models, and use a Step Functions Map state per table.

---

## Repository layout

```
├── main.tf  variables.tf  outputs.tf  providers.tf  versions.tf   root module
├── backend.tf                      remote state: S3 + native lockfile
├── bootstrap/                      once: state bucket (versioned, encrypted) + GitHub OIDC role
├── .github/workflows/               pipeline.yml (push: bootstrap.yml -> ci.yml) + cd.yml (manual, gated apply)
├── docs/RUNBOOK.md                 deploy, run, test, troubleshoot (detailed)
├── docs/STATE.md                   state design + scenarios (migrate, stuck lock, restore)
├── docs/CICD.md                    what CI checks, CD one-time setup (OIDC, state bucket)
├── bi/                             Power BI project (PBIP: TMDL model + PBIR report) + screenshots
└── modules/
    ├── vpc_config/                 VPC + public subnets (no NAT)
    ├── storage/                    S3 raw / bronze / silver / quarantine / gold (+ lifecycle)
    ├── ingestion/
    │   ├── dms/                    replication instance, endpoints, task
    │   └── s3_athena_trigger/      S3 → SQS (+DLQ) → Raw→Bronze Lambda
    ├── trans_layer/
    │   ├── glue_data_catalog/      Glue databases (raw, bronze, silver, quarantine, gold)
    │   ├── athena/                 workgroup, Bronze DDL, quarantine tables
    │   ├── lambda_trans/           catalog_manager Lambda (schema discovery)
    │   ├── spark_ecs/              Bronze → Silver: ECR image, ECS cluster + task, IAM
    │   │   └── jobs/
    │   │       ├── transforms.py        pure functions: dedup, DQ, MERGE SQL
    │   │       ├── bronze_to_silver.py  thin job wrapper
    │   │       └── tests/               pytest (15 tests)
    │   └── dbt_gold/               Silver → Gold: ECR image, ECS task, IAM
    │       └── dbt/
    │           ├── models/              sources, intermediate (ephemeral), gold + schema.yml
    │           └── tests/               singular tests + generic/ (unique_combination, value_between)
    └── orchestration/pipeline_run/ Step Functions + EventBridge Scheduler
```

The source database (schema, CDC settings, data generator) lives in a separate
folder, `Tutoring-Platform-source/`.

---

## Quick start

Prerequisites: an AWS account, Terraform ≥ 1.10 (1.13 used), Docker running (Terraform
builds the images), and the source Postgres running where DMS can reach it.

```bash
export TF_VAR_source_host=<db host>          # no defaults, no secrets in code
export TF_VAR_source_port=<db port>
export TF_VAR_database_password=<password>

# once per account: S3 state bucket + GitHub OIDC deploy role (docs/STATE.md)
(cd bootstrap && terraform init && terraform apply)

terraform init                               # S3 backend from backend.tf, S3 lockfile
terraform plan -out tfplan                   # tfplan is git-ignored: it holds the password
terraform apply tfplan                       # builds 3 images, pushes to ECR

aws stepfunctions start-execution \
  --state-machine-arn "$(terraform output -raw pipeline_state_machine_arn)"

terraform destroy                            # removes everything, including buckets
```

After `apply`, start the DMS task: Terraform creates it stopped. After
`destroy`, drop the replication slot on the source database. The full steps,
expected run outcomes and troubleshooting are in
[docs/RUNBOOK.md](docs/RUNBOOK.md). Logs: `terraform output spark_log_group_name`
and `terraform output dbt_log_group_name`.

### Run the tests
```bash
cd modules/trans_layer/spark_ecs/jobs
docker build -t spark-job-test:local .
docker run --rm --user root -v "$(pwd)":/src:ro \
  -e ICEBERG_JAR=/usr/local/lib/python3.11/site-packages/pyspark/jars/iceberg-spark-runtime-3.5_2.12-1.6.1.jar \
  --entrypoint bash spark-job-test:local \
  -c "cp -r /src /tmp/t && cd /tmp/t && pip install -q pytest==8.3.3 && python -m pytest -q tests"
```
The tests cover a double update in one transaction, insert-then-delete, the DQ
rules for each table, and a real Iceberg MERGE (insert, update, delete, bad row
held, re-run, older batch ignored). The dbt tests run on every pipeline run as
part of `dbt build`.

### CI/CD
GitHub Actions ([docs/CICD.md](docs/CICD.md)), with no AWS keys stored (OIDC):
- **CI** runs on every push and pull request: Terraform fmt + validate, the 15
  pytest tests (with Iceberg MERGE), `dbt parse`, a docker build of all 3
  images, a gitleaks scan, and then a real **`terraform plan`** with a read-only
  role. The plan of each `main` commit is saved to the state bucket.
- **CD** is manual and gated by a reviewer. It applies **exactly the plan CI
  saved** for that commit, then archives the plan, apply log and a state
  snapshot under `deployments/<time>_<sha>/` in S3.
- **State:** S3 backend with a native lockfile and versioning
  ([docs/STATE.md](docs/STATE.md)).

---

## Verified results

- **2026-11-22, Bronze → Silver: SUCCEEDED.** A DQ test script made 7 kinds of
  changes in the source database. The pipeline put exactly the 6 expected bad
  rows in quarantine with the right rule names (`email_valid`,
  `currency_3_letters`, `referee_email_valid`). It applied the double update as
  one final row and left no trace of the inserted-then-deleted booking.
- **2026-11-26, Silver → Gold, first run: 45 of 46 dbt nodes passed.**
  `assert_net_revenue_reconciles` failed with a gap of 98.00, which is
  2 purchases of 49.00 by students 270 and 330. Those students are in
  `silver.payments` but not in `silver.students`. The fix keeps orphan payments
  in Gold and adds a `warn` test that lists them. It is written but has not
  been re-run yet.

---

## Roadmap

- [x] Source DB + generator; DMS full load + CDC to S3
- [x] Raw → Bronze Iceberg (SQS, Lambdas, Athena), schema evolution
- [x] Bronze → Silver Spark job: dedup, DQ, MERGE, quarantine, 15 tests
- [x] Step Functions + hourly schedule; Terraform-only deploy and destroy
- [x] First successful end-to-end run on AWS
- [x] Silver → Gold with dbt-athena: 4 business models + 42 dbt tests, step 3 in Step Functions
- [ ] Re-run Gold with the orphan-payment fix; reconcile each model against the source Postgres
- [x] Power BI report on Gold (4 pages, PBIP in `bi/`, screenshots)
- [x] CI on every push (Terraform, pytest, dbt parse, image builds, secret scan)
- [ ] CD: S3 state backend + GitHub OIDC role, then plan/apply from Actions
- [ ] SCD2 `students_history`, AWS Budget alert
