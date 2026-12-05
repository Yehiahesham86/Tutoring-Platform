# Terraform state

## Design

| What | How | Why |
|---|---|---|
| Where | S3 `tutoring-tfstate-yh-1345`, key `tutoring-platform/terraform.tfstate` (`backend.tf`) | DevPod and the CD workflow see the same state. A laptop or container can be lost without losing track of what exists in AWS |
| Who creates the bucket | Separate root `bootstrap/`, applied once (Bootstrap workflow or DevPod); its own state then moves into the bucket | The main root can't own the bucket its state lives in: `terraform destroy` would delete it |
| Locking | S3 native lockfile (`use_lockfile = true`, Terraform ≥ 1.10), writes `<key>.tflock` | Two applies at once (DevPod + CD) would corrupt the state. No DynamoDB table needed |
| History | Bucket versioning. Old versions are kept 90 days, and the newest 20 are always kept | Roll back a corrupted state or one damaged by a bad apply |
| Protection | SSE-S3, public access blocked, ACLs off, TLS-only bucket policy, `prevent_destroy` | The state has the DB password in plain text (DMS endpoint) |
| Saved plans | CI stores the plan of each `main` commit in `plans/<UTC time>_<sha>/`; CD applies the newest one of the chosen commit | What was reviewed is what gets applied |
| Deploy archive | CD writes `deployments/<time>_<sha>/` (tfplan, plan.txt, apply.log, state snapshot, lock file) + `deployments/latest.json` | Audit trail: which commit made which state, and what is live now |
| CI/CD access | `bootstrap/` creates 2 GitHub OIDC roles: `tutoring-github-plan` (ReadOnlyAccess + lock + plans/, for main and PRs) and `tutoring-github-deploy` (admin, only for the approved `aws-prod` environment) | No AWS keys in GitHub; PR code never gets write rights |
| Cost | A few KB of objects plus requests | ~$0 |

**Trade-off:** the deploy role has `AdministratorAccess`. Terraform here
creates IAM roles, a VPC, DMS, ECS, Lambda and Glue resources, so a
least-privilege policy would come out as admin anyway. The real guard is the
trust policy: only a reviewer-approved `aws-prod` run can assume it. Planning
uses the separate read-only role.

## Scenarios

### 1. First setup (once per AWS account)
**From GitHub (recommended):** the `Bootstrap` workflow
(`.github/workflows/bootstrap.yml`) with a one-time access key. See
[CICD.md, one-time setup](CICD.md#one-time-setup-cd-fails-fast-and-the-ci-plan-is-skipped-until-it-is-done).
It applies with a local state and then migrates that state into
`bootstrap/terraform.tfstate` in the bucket it just created.

**From the DevPod** (your own credentials):
```bash
cd bootstrap
mv backend.tf backend.tf.off                # bucket doesn't exist yet -> local state first
terraform init
terraform plan -out tfplan && terraform apply tfplan
mv backend.tf.off backend.tf
terraform init -migrate-state -force-copy   # bootstrap state -> s3://…/bootstrap/terraform.tfstate
rm -f terraform.tfstate terraform.tfstate.backup tfplan
terraform output                            # role ARNs (CI/CD build them from the GitHub variable AWS_ACCOUNT_ID)
cd ..
terraform init                              # main root now uses the S3 backend
```
If the account already has a GitHub OIDC provider, apply with
`-var create_oidc_provider=false`. To skip the CD role, use
`-var create_github_deploy_role=false`.

### 2. Switching an existing checkout to the S3 backend
`terraform init` sees that the backend changed:
- **Your local `terraform.tfstate` has real content:** run
  `terraform init -migrate-state` and answer `yes`. The state is copied to S3.
  Keep the local file until `terraform plan` shows no changes, then delete it.
- **Your local file is empty (today's situation, 0 bytes):** there is nothing to
  migrate. Run `terraform init -reconfigure` and delete the empty file.

### 3. Resources exist in AWS but not in the state
This is the case today: the old state was lost, and the 2026-12-04 rename changed
every name anyway. A plan wants to create everything. Choose one:
- **Start clean (recommended here):** delete the old `stock-*` resources by
  hand (list below), then apply. Nothing in this project needs to be kept.
  Bronze and Silver can be rebuilt from Raw, and Raw from a DMS full load.
- **Keep them:** `terraform import <address> <id>` for each one, then plan
  until it shows no changes. Renamed resources (new name ≠ old name) can't be
  imported, because AWS would replace them anyway.

Old names to check and delete (pre-2026-12-04). **The DMS instance costs money
while it exists:**
- DMS: task `stock-pipeline-replication`, instance `stock-pipeline-dms`,
  endpoints `stock-postgres-source` / `stock-s3-raw-target`, subnet group
  `stock-pipeline-dms-subnets`
- S3: `stock-raw-unique-yh-toutoring-1345`, `stock-bronze-yh-toutoring-1345`,
  `stock-silver-yh-toutoring-1345`, `tutoring-quarantine-yh-toutoring-1345`,
  `tutoring-gold-yh-toutoring-1345` (and any older `*-unique12345` buckets)
- Glue DBs `stock_raw|bronze|silver|gold|quarantine`; Athena workgroup
  `stock-pipeline-workgroup`
- SQS `stock-raw-events` + `-dlq`; Lambda `stock-raw-athena-trigger`,
  `stock-bronze-catalog-manager`; ECR `stock-bronze-catalog-manager`
- IAM roles `stock-pipeline-dms-s3-access`, `stock-raw-athena-trigger-role`,
  `stock-bronze-catalog-lambda-role`
- VPC `stock-pipeline-vpc` (with its IGW, subnets, route table, SG
  `stock-pipeline-dms-sg`)
- Unchanged names (`tutoring-pipeline-run`, `tutoring-bronze-to-silver`,
  `tutoring-silver-to-gold`, ECS cluster/ECR, log groups) still exist from the
  last apply. Delete them too, or `terraform import` them.
- Source Postgres: drop the old DMS replication slot(s) after DMS is gone.

### 4. Normal change
**Through GitHub (preferred):** merge to `main` → CI stores the plan → read it
in the CI job summary → run CD → approve → apply plus archive.
**From the DevPod:** `terraform plan -out tfplan` → review →
`terraform apply tfplan`. The live state is updated in S3, but there is no
`deployments/` archive, and every CI plan made before this becomes stale.
The lock is taken automatically. CI and CD use `-lock-timeout=5m`, so they wait
instead of failing.

### 4b. Saved plan is stale / tunnel address changed
CD fails with `Saved plan is stale`: the state changed after CI planned
(another apply, a DevPod apply, or an older sha was picked). Run Actions → CI →
Run workflow on `main` for a fresh plan, then run CD again. If the Pinggy
address changed, update the `SOURCE_HOST`/`SOURCE_PORT` variables first: the
plan carries the address into the DMS endpoint.

### 4c. Roll back to an earlier deploy
Terraform has no "undo". Revert the commit on `main`, let CI plan it, and apply
that plan with CD. `deployments/<time>_<sha>/terraform.tfstate` shows what the
earlier deploy looked like. Restore the state itself (scenario 6) only if the
state is broken, never to undo infrastructure.

### 5. Stuck lock (apply was killed, laptop slept, runner cancelled)
`Error acquiring the state lock` shows a lock ID. First make sure nothing is
really running: no CD run in Actions, no other terminal. Then:
```bash
terraform force-unlock <LOCK_ID>
```
Never force-unlock while an apply is actually running.

### 6. State corrupted or wrong after an apply
```bash
B=tutoring-tfstate-yh-1345; K=tutoring-platform/terraform.tfstate
aws s3api list-object-versions --bucket $B --prefix $K \
  --query 'Versions[].[VersionId,LastModified,Size]' --output table
aws s3api get-object --bucket $B --key $K --version-id <GOOD_ID> good.tfstate
terraform state push good.tfstate      # refuses if serial is older; -force only if sure
terraform plan                         # check before doing anything else
rm good.tfstate                        # it contains the password
```

### 7. `terraform destroy` of the pipeline
The pipeline is removed and the state bucket stays. Its state file becomes an
empty state. The next `apply` starts from zero. Nothing else to do.

### 8. Removing everything, including the state bucket
1. `terraform destroy` in the root.
2. In `bootstrap/main.tf`, set `prevent_destroy = false`.
3. Empty the bucket including all versions (S3 console → Empty, or
   `aws s3api delete-objects` over `list-object-versions`).
4. `terraform destroy` in `bootstrap/`.

### 9. Bucket exists but the bootstrap state is missing
The bootstrap state normally lives in the bucket (`bootstrap/terraform.tfstate`).
If the bucket was made by hand, or the state object was deleted, the Bootstrap
workflow (push or `mode = oidc`) **adopts automatically**: job `plan` imports
and shows the plan, job `adopt` applies it after `aws-prod` approval (only if
the re-made plan has the same fingerprint and deletes nothing) and moves the
state into the bucket. If the OIDC roles are gone too, run **Bootstrap** with `mode = setup`,
`adopt = true`. It imports the bucket, its settings, the 2 roles, their policies
and the OIDC provider into a fresh state. Anything not found in AWS shows up as
"create" in the plan. Run it with `apply = false` first and read the plan, then
with `apply = true`, which applies and moves the state into the bucket.
Or from the DevPod:
```bash
cd bootstrap && terraform init               # backend = the existing bucket
terraform import aws_s3_bucket.state tutoring-tfstate-yh-1345
# + aws_s3_bucket_versioning.state, _public_access_block, _server_side_encryption_configuration,
#   _lifecycle_configuration, _ownership_controls, _policy (all with the bucket name as id),
#   aws_iam_role.github_plan[0] / github_deploy[0] (role names), OIDC provider (its ARN)
terraform plan                               # until: No changes
```

### 10. Drift (someone changed AWS in the console)
`terraform plan -detailed-exitcode` exits with 2 when AWS differs from the code.
This is planned as a weekly check (monitoring plan). Fix it by re-applying the
code, or by changing the code to match AWS if the console change was wanted.

### 11. Secrets in state
State and plan files contain the DB password. Never commit them
(`*.tfstate*` and `tfplan` are git-ignored), never upload plan artifacts in CI,
and delete local copies after a restore (scenario 6). Only the admin user and
the deploy role can read the bucket.
