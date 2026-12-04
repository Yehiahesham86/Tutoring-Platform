# CI/CD

Two GitHub Actions workflows in `.github/workflows/`.

## CI (`ci.yml`): every push to `main` and every pull request

| Job | What it checks | Needs AWS? |
|---|---|---|
| Terraform fmt + validate | `terraform fmt -check -recursive`, `init -backend=false`, `validate` | no |
| Spark transforms (pytest) | the 15 tests in `modules/trans_layer/spark_ecs/jobs/tests`, on PySpark 3.5.4 + Java 17 + Iceberg 1.6.1 (same versions as the job image), including the real Iceberg MERGE tests | no |
| dbt parse (Gold) | `dbt parse` of the Gold project with dummy env vars (models, refs, sources and tests compile; no Athena connection) | no |
| Build image ×3 | `docker build` of the Spark, dbt and catalog_manager images (no push), layer cache in GitHub Actions | no |
| Secret scan | gitleaks over the pushed commits | no |

CI has no AWS credentials, so a pull request cannot change or read the AWS account.

## CD (`cd.yml`): manual, plan, then a gated apply

Run it from Actions → **CD - Terraform** → *Run workflow*. Inputs:
`source_host` and `source_port` (the Pinggy tunnel changes every session),
plus `apply` (default false).

1. **plan** always runs `terraform plan` against the S3 state backend.
2. **apply** runs only when `apply = true` and a reviewer approves the
   `aws-prod` environment. It plans again and applies that saved plan.
   Plan files never leave the runner, because they hold the DB password.

The root module has **no backend block**, so local runs from the DevPod still
work. CD adds a backend at run time in `backend_ci.tf` (git-ignored), through
`.github/actions/tf-init`.

### One-time setup (not done yet: CD fails fast until it is)

1. **State bucket.** Create an S3 bucket for Terraform state, for example
   `tutoring-tfstate-<suffix>`, with versioning, SSE and public access blocked.
   Locking uses the S3 native lockfile (`use_lockfile`), so DynamoDB is not
   needed.
2. **Move state into it.** Today there is no usable state: the local
   `terraform.tfstate` is 0 bytes. Either import the live resources, or destroy
   them and apply fresh through CD. Without this step a plan wants to create
   everything, and the apply fails on `EntityAlreadyExists`.
3. **GitHub OIDC in AWS.** Add the identity provider
   `token.actions.githubusercontent.com` (audience `sts.amazonaws.com`) and a
   role `tutoring-github-deploy`. Its trust policy must be limited to this repo:
   ```json
   "Condition": {
     "StringEquals": { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
     "StringLike":   { "token.actions.githubusercontent.com:sub": "repo:Yehiahesham86/Tutoring-Platform:*" }
   }
   ```
   Give it the permissions Terraform needs (S3, Glue, Athena, Lambda, SQS, ECS,
   ECR, IAM, DMS, EC2/VPC, Step Functions, Scheduler, Logs) plus read/write on
   the state bucket. No long-lived access keys are stored in GitHub.
4. **GitHub settings** (Settings → Secrets and variables → Actions):
   - variables: `AWS_DEPLOY_ROLE_ARN`, `TF_STATE_BUCKET`, and optionally
     `TF_STATE_LOCK_TABLE` if you prefer a DynamoDB lock
   - secret: `TF_VAR_DATABASE_PASSWORD`
   - environment `aws-prod` with yourself as required reviewer
5. After an apply, start the DMS task by hand. Terraform creates it stopped
   (see [RUNBOOK](RUNBOOK.md)).

### Cost note
CD only runs when you start it. Every apply builds and pushes 3 images to ECR
(about 2 GB in total, over the 500 MB free tier), so run `terraform destroy`
when you are done.
