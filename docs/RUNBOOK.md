# Runbook — Tutoring Platform CDC Pipeline on AWS

How to deploy, run, test, check and tear down the pipeline. For the project
overview, design and results see the [README](../README.md).

> **Status (2026-11-26):** Source → Raw → Bronze → Silver → quarantine → Gold
> runs on AWS. In the first Gold run, 45 of 46 dbt nodes passed and
> `assert_net_revenue_reconciles` failed on 2 orphan payments. The fix (keep
> orphan payments + a `warn` test) is written but has not been re-run yet.

---

## 1. Business questions (Gold layer)

1. **Teacher utilization**: completed vs. booked classes per teacher per week → `tutoring_gold.gold_teacher_utilization_weekly`
2. **Cancellation & no-show rate**: by teacher and by cancel reason → `tutoring_gold.gold_cancellation_rates`
3. **Net revenue per student**: purchases minus refunds → `tutoring_gold.gold_net_revenue_per_student`
4. **Referral funnel**: invited → trial → converted (and expired) → `tutoring_gold.gold_referral_funnel`

Source tables (Postgres schema `app`): `teachers`, `students`,
`class_bookings`, `payments`, `referrals`. The database and the data generator
live in the source repo (`Tutoring-Platform-source/`) and use fake data only.

---

## 2. Architecture

```
Local Postgres 16 (Docker, wal_level=logical)          ../Tutoring-Platform-source
   │  Pinggy TCP tunnel (make tunnel)
   ▼
AWS DMS  dms.t3.small, full load + CDC                  modules/ingestion/dms
   ▼
S3 Raw   raw/app/<table>/YYYY/MM/DD/*.parquet           modules/storage/s3_raw
   │  S3 ObjectCreated (.parquet) notification
   ▼
SQS tutoring-raw-events  (+ DLQ after 5 tries)             modules/ingestion/s3_athena_trigger
   │
   │   EventBridge Scheduler, rate(1 hour)              modules/orchestration/pipeline_run
   │        ▼
   │   Step Functions  tutoring-pipeline-run
   │   ┌──────────────────────────────────────────────────────────────────┐
   └──►│ 1 RawToBronze   trigger Lambda {"drain": true}                   │
       │    for each queued file:                                         │
       │      catalog_manager Lambda → Raw Glue table from the file schema│
       │      Athena INSERT INTO Bronze Iceberg (append-only)             │
       │    loops while the Lambda ran short on time (max 10)             │
       │                                                                  │
       │ 2 BronzeToSilver  only if ≥1 file loaded                         │
       │    ECS Fargate task (1 vCPU / 3 GB), Spark local mode, ≤ 30 min  │
       │      read Bronze rows added since the last run (Iceberg snapshots)│
       │      keep the latest event per key                               │
       │      DQ rules per table                                          │
       │        good → MERGE INTO Silver Iceberg (insert/update/delete)   │
       │        bad  → quarantine bucket (parquet) → Athena tables        │
       │    container exit code must be 0                                 │
       │                                                                  │
       │ 3 SilverToGold    only after a good Silver run                   │
       │    ECS Fargate task (0.25 vCPU / 0.5 GB), ≤ 15 min               │
       │      dbt build --target aws (dbt-athena)                         │
       │        4 Gold Iceberg tables (full rebuild) + 42 data tests      │
       │    container exit code must be 0 (failing test = run FAILED)     │
       └──────────────────────────────────────────────────────────────────┘
                 then: Athena → Power BI Desktop (ODBC, by hand)
```

### Layers

| Layer | Where | Format | Written by |
|---|---|---|---|
| Raw | `s3://tutoring-raw-yh-1345/raw/app/<table>/` | DMS parquet (`Op`, `dms_ts`, source columns, `dms_change_seq`) | DMS |
| Bronze | Glue DB `tutoring_bronze`, `s3://tutoring-bronze-yh-1345/iceberg/` | Iceberg, append-only: every I/U/D event + `source_file`, `ingested_at` | trigger Lambda via Athena |
| Silver | Glue DB `tutoring_silver`, `s3://tutoring-silver-yh-1345/iceberg/` | Iceberg, 1 row per key (current state) | Spark job (MERGE) |
| Quarantine | `s3://tutoring-quarantine-yh-1345/<table>/window=<start>_<end>/`, Glue DB `tutoring_quarantine` | parquet + `dq_errors`, `run_id`, `quarantined_at`; expires after 30 days | Spark job |
| Gold | Glue DB `tutoring_gold`, `s3://tutoring-gold-yh-1345/iceberg/<schema>/<table>/<uuid>/` | Iceberg, rebuilt on every run | dbt-athena |

The Silver job records each run in `tutoring_silver.etl_control`: the table, the
Bronze snapshot window, the number of events read, and the number of good and
bad rows.

Bucket names are the defaults in `modules/storage/*/variable*.tf`. Get the
deployed ones with `terraform output` (`bronze_bucket_name`,
`silver_bucket_name`, `quarantine_bucket_name`, `gold_bucket_name`).

---

## 3. Repository layout

```
pipeline-infra/
├── main.tf  variables.tf  outputs.tf  providers.tf  versions.tf   root module: wires module outputs into module inputs
├── docs/RUNBOOK.md                     this file
└── modules/
    ├── vpc_config/                     VPC + public subnets (no NAT gateway)
    ├── storage/
    │   ├── s3_raw/  s3_bronze/  s3_silver/  s3_quarantine/  s3_gold/
    ├── ingestion/
    │   ├── dms/                        replication instance, endpoints, task (app.% tables)
    │   └── s3_athena_trigger/          S3 → SQS (+DLQ), trigger Lambda (lambda_function.py)
    ├── trans_layer/
    │   ├── glue_data_catalog/          Glue DBs tutoring_raw / tutoring_bronze / tutoring_silver / tutoring_gold / tutoring_quarantine
    │   ├── athena/                     workgroup, Bronze table DDL (tables.tf), quarantine tables (quarantine.tf)
    │   ├── lambda_trans/               catalog_manager Lambda (container image in ECR)
    │   ├── spark_ecs/                  Bronze → Silver: ECR image, ECS cluster + task definition, IAM
    │   │   └── jobs/
    │   │       ├── Dockerfile          python 3.11 + Java 17 + PySpark 3.5.4 + Iceberg 1.6.1 + hadoop-aws
    │   │       ├── bronze_to_silver.py job: args, read window, MERGE, quarantine, control table
    │   │       ├── transforms.py       pure functions: dedup, DQ rules, MERGE SQL
    │   │       └── tests/              pytest (15 tests, incl. real Iceberg MERGE)
    │   └── dbt_gold/                   Silver → Gold: ECR image, ECS task definition (same cluster), IAM
    │       └── dbt/
    │           ├── Dockerfile          python 3.11 slim, dbt-core 1.11.7 + dbt-athena 1.11.2, user dbt
    │           ├── profiles.yml        all values from env vars; credentials = ECS task role
    │           ├── models/
    │           │   ├── sources.yml     silver (5 tables) + bronze class_bookings, PK + link tests
    │           │   ├── intermediate/   int_class_bookings (ephemeral)
    │           │   └── gold/           4 models + schema.yml (tests)
    │           └── tests/              4 singular tests + generic/ (unique_combination, value_between)
    └── orchestration/
        └── pipeline_run/               Step Functions state machine + EventBridge Scheduler
```

---

## 4. Deploy, run, destroy

Terraform runs **in the DevPod** (Linux devcontainer), not from the Windows host.
The host has no AWS credentials. If the DevPod container was rebuilt, run
`aws configure` in it again.

### Before you start
1. Start the source database and the tunnel (in the source repo, `Tutoring-Platform-source/`):
   ```bash
   make up        # Postgres + generator
   make tunnel    # Pinggy: prints host + port; free URLs change every session
   ```
2. Make sure **Docker is running**: Terraform builds 3 images
   (catalog_manager, Spark job, dbt) with the docker provider.
3. Set the variables. They have no defaults, and nothing secret goes in the code:
   ```bash
   export TF_VAR_source_host=<pinggy host>
   export TF_VAR_source_port=<pinggy port>
   export TF_VAR_database_password=<POSTGRES_PASSWORD from the source .env>
   ```

### Deploy
```bash
terraform init
terraform plan -out tfplan     # tfplan is git-ignored: it contains the password
terraform apply tfplan
```
Terraform builds the three images and pushes them to ECR. The first Spark
image build takes about 10 minutes. An image is rebuilt only when a file in
its folder changes.

**Start DMS after apply.** Terraform creates the task stopped
(`start_replication_task = false` in `modules/ingestion/dms/task.tf`):
```bash
aws dms start-replication-task --start-replication-task-type start-replication \
  --replication-task-arn "$(aws dms describe-replication-tasks \
     --filters Name=replication-task-id,Values=tutoring-pipeline-replication \
     --query 'ReplicationTasks[0].ReplicationTaskArn' --output text)"
```
The source DB then shows an **active** replication slot
(`SELECT slot_name, active FROM pg_replication_slots;`).

### Run
The schedule starts a run every hour, and the first one comes 1 hour after
apply. To start one now:
```bash
aws stepfunctions start-execution \
  --state-machine-arn "$(terraform output -raw pipeline_state_machine_arn)"
```

| Run ends in | Meaning |
|---|---|
| `Done` | files were loaded to Bronze, Spark finished with exit 0, and `dbt build` passed |
| `NoNewData` | the queue was empty; no Spark or dbt task was started ($0) |
| `SkipBusy` | another run was still going |
| `RawToBronzeFailed` / `RawFilesFailed` | the trigger Lambda failed, or some Raw files failed; those files retry next run, then go to the DLQ |
| `BronzeToSilverFailed` | the Spark task failed, exited non-zero or hit the 30-minute timeout; Gold was not run. Logs: `terraform output spark_log_group_name` |
| `SilverToGoldFailed` | a dbt model or a test with severity error failed, or the 15-minute timeout was hit. Logs: `terraform output dbt_log_group_name` (stream `silver-to-gold/dbt/<task id>`) |

Gold only runs after Silver changed. With no new Bronze rows, Gold stays as it is.

### Destroy
```bash
terraform destroy
```
Everything is set to be removed even when it isn't empty: buckets
(`force_destroy`, Gold included), ECR repos (`force_delete`), Docker images
(local and remote), IAM roles (`force_detach_policies`), the Athena
workgroup, and the log groups. Dropping a Glue database also drops its tables.
Afterwards, also delete the DMS replication slot on the source DB. An abandoned
slot keeps WAL and fills the disk.

---

## 5. Bronze → Silver job

1. **Incremental read.** The job reads the Bronze rows appended between the
   last processed Iceberg snapshot (from `etl_control`) and the current one.
   Unlike a filter on `ingested_at`, this is exact even when two loads commit
   out of order.
2. **Latest event per key.** Ordered by `dms_ts` desc, then `dms_change_seq`
   desc. This handles two updates of the same row in one transaction: they
   have the same commit time but a different change sequence.
3. **Data quality.** Each rule is a Spark column expression; the names of the
   failed rules are collected in `dq_errors`. A rule that evaluates to NULL
   counts as failed. Delete events only need the base rules.
4. **MERGE into Silver.** An event is applied only if it is as new as the
   Silver row or newer, so re-running a window changes nothing. A delete
   removes the row. A bad latest event leaves the Silver row unchanged.
5. **Quarantine.** Bad rows are written to `window=<start>_<end>/` in
   overwrite mode, so a re-run doesn't duplicate them.
6. **Schema changes.** The trigger Lambda adds a new source column to Bronze
   (`ALTER TABLE ADD COLUMNS`), and the job adds it to Silver. A changed column
   type stops the file on purpose.

### DQ rules (`jobs/transforms.py`, copied from the source `CHECK` constraints)

| Table | Rules |
|---|---|
| all | key not null, `op` in I/U/D, `dms_ts` not null, `created_at` / `updated_at` not null |
| teachers | full_name, country not null; `email_valid`; `hourly_rate_positive`; status in active/inactive |
| students | full_name, country not null; `email_valid`; plan in trial/basic/premium; status in active/paused/churned; `not_self_referred` |
| class_bookings | student/teacher/scheduled_at not null; duration 25 or 50; status allowed; cancel_reason allowed and set **only** when cancelled |
| payments | student_id not null; type purchase/refund; plan basic/premium; `amount_positive`; `currency_3_letters` (`^[A-Z]{3}$`); `refund_of` set only for refunds |
| referrals | referrer_id not null; `referee_email_valid`; status allowed; referee_id set once trial/converted |

The source database already enforces most of these rules with CHECK
constraints, so the only rules source data can fail are the email, currency
and referee email formats. The other rules catch data that the **pipeline
itself** breaks, such as a bad cast, a wrong column mapping or a truncated
file.

### Reading the bad rows (Athena, workgroup `tutoring-pipeline-workgroup`)
```sql
-- every bad student row, newest first
SELECT student_id, email, dq_errors, run_id, quarantined_at
FROM tutoring_quarantine.students
ORDER BY quarantined_at DESC;

-- which rules fail most
SELECT rule, count(*) AS bad_rows
FROM tutoring_quarantine.payments CROSS JOIN UNNEST(dq_errors) AS t(rule)
GROUP BY rule ORDER BY bad_rows DESC;

-- which run window a row came from
SELECT payment_id, currency, "$path" FROM tutoring_quarantine.payments;
```
Or download them: `aws s3 cp s3://tutoring-quarantine-yh-1345/students/ ./q --recursive`.

---

## 6. Silver → Gold (dbt)

The ECS task runs `dbt build --target aws`. Every connection value comes from
task-definition env vars (`ATHENA_WORKGROUP`, `ATHENA_RESULTS_LOCATION`,
`GOLD_DATA_DIR`, `GOLD_SCHEMA`, `SILVER_SCHEMA`, `BRONZE_SCHEMA`,
`DBT_THREADS`), and the AWS credentials come from the task role. There are no
secrets in the image.

| Model | Grain | Source |
|---|---|---|
| `int_class_bookings` *(ephemeral, no table)* | booking | Silver `class_bookings` + the last Bronze `op='D'` event of every booking missing from Silver (hard deletes) |
| `gold_teacher_utilization_weekly` | teacher × ISO week | `int_class_bookings`, Silver `teachers` |
| `gold_cancellation_rates` | teacher × week × reason (`no_show` is its own reason) | `int_class_bookings` |
| `gold_net_revenue_per_student` | student (0 when they never paid; orphan students with NULL name/plan) | Silver `payments`, `students` |
| `gold_referral_funnel` | referrer × invite month; "reached trial" = `referee_id` set | Silver `referrals`, `students` |

### Tests
| Kind | What |
|---|---|
| Source (`sources.yml`) | PK `unique` + `not_null` on the 5 Silver tables; `refund_of` → `payment_id`; `payments.student_id` → `students` with **severity warn** (lists orphan students, doesn't fail the run) |
| Model (`gold/schema.yml`) | grain unique (`unique_combination`), `not_null`, teacher relationships, `accepted_values` on reason/outcome, rates between 0 and 1 (`value_between`) |
| Singular (`tests/`) | `assert_net_revenue_reconciles` (Gold total = Silver purchases − refunds), `assert_bookings_reconcile` (Q1 booked / Q2 lost = `int_class_bookings` counts), `assert_referral_funnel_ordered` (invited ≥ trial ≥ converted), `assert_single_currency` (all USD, until FX rates exist) |

A test with severity error that fails makes dbt exit 1. The task then exits
non-zero and the run ends in `SilverToGoldFailed`.

### Checking Gold (Athena)
```sql
SELECT * FROM tutoring_gold.gold_teacher_utilization_weekly ORDER BY week_start DESC, teacher_id;
SELECT reason, sum(lost_classes) AS lost, sum(hard_deleted_classes) AS hard_deleted
FROM tutoring_gold.gold_cancellation_rates GROUP BY reason;
SELECT sum(net_revenue) FROM tutoring_gold.gold_net_revenue_per_student;
SELECT * FROM tutoring_gold.gold_referral_funnel ORDER BY invite_month DESC;
```
**Reconcile** each answer against the same question asked directly in the
source Postgres (`make psql` in the source repo). Expect differences only for
rows still in quarantine and for changes DMS hasn't delivered yet.

### Compile locally (no AWS)
```bash
cd modules/trans_layer/dbt_gold/dbt
python -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
export AWS_REGION=us-east-1 GOLD_SCHEMA=tutoring_gold SILVER_SCHEMA=tutoring_silver BRONZE_SCHEMA=tutoring_bronze \
       ATHENA_WORKGROUP=x ATHENA_RESULTS_LOCATION=s3://x/ GOLD_DATA_DIR=s3://x/
dbt parse --profiles-dir . && dbt compile --profiles-dir .
```
`dbt compile` here doesn't query Athena. Running models or tests needs AWS
credentials and the real workgroup.

---

## 7. Serving (Power BI, local, by hand)

1. Install the Amazon Athena ODBC driver and create a DSN: `tutoring-gold`,
   region `us-east-1`, workgroup `tutoring-pipeline-workgroup`, database
   `tutoring_gold`.
2. In Power BI Desktop, use Get data → ODBC → `tutoring-gold` in Import mode.
3. Refresh after a pipeline run that ends in `Done`.

The model has `Calendar` and `Teachers` tables, 5 relationships and 18
measures. The report (4 pages) is a PBIR project outside this repo; it has not
been opened and checked in Desktop yet. Values checked on 2026-11-26: net
revenue 17,749 = gross 22,698 − refunds 4,949; utilization 76.0%,
cancellation rate 23.3%, referral conversion 33.1%.

---

## 8. Testing

### Unit + Iceberg tests for the Spark job (run inside the job image, ~1 min)
```bash
cd modules/trans_layer/spark_ecs/jobs
docker build -t spark-job-test:local .
docker run --rm --user root -v "$(pwd -W)":/src:ro \
  -e ICEBERG_JAR=/usr/local/lib/python3.11/site-packages/pyspark/jars/iceberg-spark-runtime-3.5_2.12-1.6.1.jar \
  --entrypoint bash spark-job-test:local \
  -c "cp -r /src /tmp/t && cd /tmp/t && pip install -q pytest==8.3.3 && python -m pytest -q tests"
```
(`$(pwd -W)` is for Git Bash on Windows; use `$(pwd)` on Linux.) Result: 15 passed.

### End-to-end DQ test against the real pipeline
In the source repo (`Tutoring-Platform-source/`):
```bash
docker exec -i tutoring-source-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < scripts/dq_test_changes.sql
```

| Case | Change | Expected |
|---|---|---|
| 1 | student insert + 2 updates in one transaction | Silver: 1 row, plan `premium` |
| 2 | student email without `@` | quarantine `[email_valid]` |
| 3 | valid student "DQ Test Held" | Silver: 1 row |
| 4 | payment currency `usd` | quarantine `[currency_3_letters]` |
| 5 | referral email without `@` | quarantine `[referee_email_valid]` |
| 6 | cancelled booking inserted then deleted | nothing in Silver or quarantine; Gold counts it as a hard-deleted cancellation |
| 7 | `plan='gold'`, `amount=-5` | rejected by the database itself |

Run `scripts/dq_test_changes_step2.sql` **after** the first pipeline run. It
breaks case 3's email; Silver must keep the old row and quarantine gets the update.

To get more data, run a burst of about 300 changes:
`docker exec tutoring-generator python simulate.py --iterations 30 --actions-per-tick 10 --sleep 0.2`

### Results
- **2026-11-22:** Bronze → Silver run SUCCEEDED. The quarantine held exactly
  students 271/331, payments 196/245 and referrals 115/141, with the expected
  rule names.
- **2026-11-26:** first Gold run, 45 of 46 dbt nodes passed.
  `assert_net_revenue_reconciles` failed with a gap of 98.00: 2 purchases of
  49.00 by students 270 and 330, which are in `silver.payments` but not in
  `silver.students`. The fix is written but has not been re-run yet.

---

## 9. Cost

| Item | Cost |
|---|---|
| DMS `dms.t3.small` | the main cost while it exists (billed hourly, can't be stopped) → **destroy after use** |
| Spark on Fargate | about $0.005 per 5-minute run, only when new data arrived; $0 between runs |
| dbt on Fargate | 0.25 vCPU / 0.5 GB for about 1–2 minutes per run: fractions of a cent |
| Athena | billed per data scanned; tiny tables (a Gold rebuild costs about $0.0004) |
| Lambda, SQS, Step Functions, Scheduler, Glue Catalog | inside the free tier at this volume |
| ECR | Spark image about 1 GB (more than the 500 MB free) → about $0.10 per GB-month; each repo keeps its last 2 images |
| S3 | a few MB; quarantine expires after 30 days |
| Power BI Desktop | free, runs locally |

Not used on purpose: NAT gateway (each Fargate task gets a public IP instead),
EMR (account vCPU quota is 0), Glue jobs, Glue crawlers, Kinesis, Redshift,
QuickSight.

---

## 10. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| ECS shows no tasks | Normal: there is no ECS service. A task only runs during a pipeline run that loaded new files. Check the **Stopped** filter (tasks stay listed for about 1 hour), then `aws stepfunctions get-execution-history`; the RawToBronze output shows `{loaded, skipped, failed}`. |
| Run ends `NoNewData` but data was changed | DMS hasn't written the CDC file yet, or the DMS task or Pinggy tunnel is down. Check `ApproximateNumberOfMessages` on `tutoring-raw-events`. |
| `SilverToGoldFailed` | Read the dbt log stream: it names the failing model or test. To see failing rows, run the compiled test SQL from the log in Athena. A permission error means the dbt task role (`dbt_gold/iam.tf`) needs another Glue/S3 action. |
| `assert_net_revenue_reconciles` fails | A payment or refund dropped out of a join. Check the `warn` output of the `payments.student_id` source test (orphan students) and the `refund_of` test. |
| A step was green but the job crashed (old runs) | `ecs:runTask.sync` treats any stopped task as a success. Both ECS steps now check `$.Containers[0].ExitCode`. |
| `not authorized to create managed-rule` on apply | The Step Functions role's policy must exist before the state machine (fixed with `depends_on`). If it still fails once, IAM is still propagating; run apply again. |
| `EntityAlreadyExists` / subnet group exists on apply | Leftovers from an older, lost state → `terraform import` them, or delete them. |
| Apply fails while building images | Docker isn't running, or the Docker disk is full (`docker system df`, `docker builder prune`). |
| EMR `exceeded the maximum concurrent vCPUs` | The account quota is 0, which is why Spark runs on ECS Fargate. |
| DMS `server closed the connection unexpectedly` | The free tunnel drops parallel connections during full load. Fix: `FullLoadSettings.MaxFullLoadSubTasks = 1` in `replication_task_settings` (`dms/task.tf`). **Not currently set**; the 2026-11-22 full load worked without it. |
| `dms.t3.micro` not orderable | Not available in us-east-1; use `dms.t3.small`. |
| Messages "in flight" for 30 minutes | A failed file stays invisible for the visibility timeout, then retries; after 5 tries it goes to the DLQ. |
| Source disk growing | An inactive replication slot is holding WAL → `SELECT pg_drop_replication_slot('<name>')` once you've confirmed DMS doesn't use it. |

---

## 11. Design decisions (short)

- **CDC, not snapshots:** daily snapshots never see hard deletes (cancelled bookings).
- **Bronze is append-only:** every event is kept for replay and audit; the MERGE happens only in Silver.
- **Scheduled drain, not one Lambda per file:** one load at a time means no Iceberg commit conflicts, and idle hours cost $0. Trade-off: up to 1 hour of latency.
- **Own PySpark DQ rules, not Glue Data Quality:** Glue DQ's row-level results only work inside Glue jobs (paid DPUs). Our rules run in the same Spark job and are unit-tested.
- **Spark on ECS Fargate, not EMR Serverless:** the EMR vCPU quota is 0. The code is the same, billing is per second, and nothing is left running.
- **Quarantine as unpartitioned Athena tables:** Athena reads every `window=` subfolder, so there's no crawler and no partition upkeep.
- **dbt on Fargate, not Lambda:** no 15-minute cap. dbt only waits on Athena, so the smallest task size is enough.
- **Gold full rebuild:** idempotent and picks up late deletes; incremental models only at scale.
- **Hard-deleted bookings from Bronze delete events:** Q1 and Q2 use one booking set. Trade-off: deleted rows skip the Spark DQ rules.
- **Orphan payments kept in Gold:** revenue must not disappear because a student row is quarantined or not merged yet.
- **Terraform only:** no shell scripts. `apply` builds everything, including the images, and `destroy` removes everything.

## 12. Roadmap

- [x] Source DB + generator, DMS full load + CDC to Raw
- [x] Raw → Bronze Iceberg (SQS, Lambdas, Athena)
- [x] Bronze → Silver Spark job with DQ, MERGE, quarantine + 15 tests
- [x] Step Functions + hourly schedule, Terraform-only deploy/destroy
- [x] First successful end-to-end run on AWS (2026-11-22)
- [x] Silver → Gold: dbt-athena, 4 models + 42 tests, step 3 in Step Functions (first run 2026-11-26)
- [ ] Re-run Gold with the orphan-payment fix; reconcile each model against the source Postgres
- [ ] Power BI report: check the 4 pages in Desktop
- [ ] CI (pytest on push), AWS Budget alert, screenshots, final `terraform destroy`
