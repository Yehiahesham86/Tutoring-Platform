# CI/CD

```
push / PR ──► CI ─ fmt+validate · pytest · dbt parse · docker build ×3 · gitleaks
                     │ all green
                     ▼
               terraform plan  (role tutoring-github-plan: READ-ONLY)
                     │ main only
                     ▼
     s3://tutoring-tfstate-yh-1345/plans/<sha>/  tfplan · plan.txt · lock file · meta.json · build-artifacts.tar.gz
                     │
you: Run "CD - Terraform" (sha) ──► approve aws-prod ──► download that plan
                     │                                    checkout that sha
                     ▼
               terraform apply tfplan   (role tutoring-github-deploy: admin)
                     │   backend writes the live state: tutoring-platform/terraform.tfstate
                     ▼
     s3://…/deployments/<time>_<sha>/  tfplan · plan.txt · apply.log · terraform.tfstate · lock file
     s3://…/deployments/latest.json    last successful deploy
```

## CI (`ci.yml`): every push to `main`, every pull request, or run by hand

| Job | What it checks | AWS |
|---|---|---|
| Terraform fmt + validate | `fmt -check`, `init -backend=false`, `validate` for the root and `bootstrap/` | none |
| Spark transforms (pytest) | the 15 tests on PySpark 3.5.4 + Java 17 + Iceberg 1.6.1 (same as the job image), including real Iceberg MERGE | none |
| dbt parse (Gold) | Gold models, refs, sources and tests compile (dummy env, no Athena connection) | none |
| Build image ×3 | the Spark, dbt and catalog_manager images build (no push) | none |
| Secret scan | gitleaks over the pushed commits | none |
| **Terraform plan** | real `terraform plan` against AWS + the S3 state, after all the checks above pass. Result in the job summary. **On main** the saved plan goes to `plans/<sha>/` | read-only role |

- The plan job is **skipped** until the repo variable `AWS_ACCOUNT_ID` exists, and
  for pull requests from forks (they get no secrets or OIDC token).
- The plan job can't change AWS: `tutoring-github-plan` has `ReadOnlyAccess` plus
  only the state lock and `plans/` upload. That matters because PR code runs in
  it. It does read the state, which contains the DB password, so only people
  you trust should be able to push branches.
- PR plans are only for review. Only plans of commits on `main` are stored and
  deployable.
- A main run is never cancelled by a newer push. A killed plan could leave the
  state lock behind.

## CD (`cd.yml`): manual, applies the CI plan unchanged

Actions → **CD - Terraform** → Run workflow (from `main`). Optional input:
`sha`. Empty means the latest commit on main.

1. **Approval first:** the job uses environment `aws-prod`, so nothing runs
   until a reviewer approves. Only after that can the job get the admin
   role: its trust policy accepts only `environment:aws-prod`.
2. It checks that the commit is on `main`, then checks out **that commit**.
   Images are built from the same code the plan was made from.
3. It downloads `plans/<sha>/`: the plan, its text, the provider lock file
   (`init -lockfile=readonly`, so the same provider versions as the plan) and
   `build-artifacts.tar.gz`. That archive holds the files the plan *built*,
   such as the Lambda zip from `archive_file`. They're git-ignored, so a fresh
   checkout doesn't have them, and the plan pinned their hash.
   Credentials are never saved in the plan: the ECR login is an `ephemeral`
   value, fetched again at apply by the deploy role.
4. `terraform apply tfplan`. There is no new plan and no `-auto-approve`: the
   saved plan is the approval.
5. It **archives** to `deployments/<UTC time>_<sha>/`: the applied `tfplan`,
   `plan.txt`, `apply.log`, a `terraform.tfstate` snapshot taken after the
   apply, the lock file and `deployment.json`. This also happens when the apply
   fails, so the log is kept. `deployments/latest.json` moves only on success:
   it is the answer to "what is deployed right now?".
6. Local copies of the plan and state are deleted from the runner.

The live state is written by the S3 backend itself during apply. The snapshot
in `deployments/` is an extra copy per deploy. Versioning in the bucket also
keeps every earlier version of the live state.

### Why plan files never go to GitHub artifacts
`tfplan` and the state hold the DB password in plain text. They stay in the
state bucket: private, SSE encrypted, TLS-only. Saved plans expire after 30
days and deploy archives after 365 (`bootstrap/` lifecycle rules).

### Stale plan
Terraform refuses a saved plan when the state changed after it was made
(`Saved plan is stale`): another apply happened, or the DevPod applied. Make a
fresh one with Actions → CI → Run workflow on `main`, then run CD again. The
same applies when the Pinggy tunnel address changed: update the variables and
re-run CI.

## One-time setup (CD fails fast and the CI plan is skipped until it is done)

Order: Bootstrap workflow → GitHub variables/secret/environment → push to main (CI makes the first plan) → CD.

1. **Bootstrap from GitHub** (no local AWS credentials needed):
   1. IAM console → Users → create `github-bootstrap` → attach `AdministratorAccess`
      → Security credentials → **Create access key** (use case: "Application
      running outside AWS").
   2. GitHub → Settings → Environments → **New environment `aws-bootstrap`** →
      Required reviewers: you → **Environment secrets** `AWS_ACCESS_KEY_ID`,
      `AWS_SECRET_ACCESS_KEY`. These are environment secrets, not repo secrets,
      so only this approved job can read them.
   3. Actions → **Bootstrap** → Run with `apply = false` → approve → read the plan
      (`Plan: 11 to add`) and the leftover `stock-*` report.
   4. Run again with `apply = true` → approve. It creates the bucket and roles
      and moves its own state into `s3://tutoring-tfstate-yh-1345/bootstrap/terraform.tfstate`.
      The job summary shows the account ID to put in `AWS_ACCOUNT_ID`.
   5. **Delete the access key** (IAM → user → Security credentials → Delete,
      or delete the whole user) and the 2 environment secrets. From then on,
      everything uses OIDC.
   - The alternative is the DevPod, with your own credentials: see
     [STATE.md scenario 1](STATE.md#1-first-setup-once-per-aws-account).
2. **DevPod on the new backend** (only if you also run Terraform locally):
   `terraform init -reconfigure` (the old local state is empty). Before the
   first apply, remove the old `stock-*` resources reported by Bootstrap: [STATE.md scenario 3](STATE.md#3-resources-exist-in-aws-but-not-in-the-state).
3. **GitHub** (Settings → Secrets and variables → Actions):
   - variable `AWS_ACCOUNT_ID` (12 digits). CI and CD build the role ARNs
     themselves: `arn:aws:iam::<AWS_ACCOUNT_ID>:role/tutoring-github-plan` and
     `.../tutoring-github-deploy` (the names are fixed in `bootstrap/github_oidc.tf`).
     That means no hand-copied ARN that can be swapped or pasted with a trailing
     space. An account ID or ARN is not a credential: only a token from this repo
     that matches a role's trust policy can use the role.
   - variables: `SOURCE_HOST` and `SOURCE_PORT`
     (the Pinggy address; update it when the tunnel restarts, e.g.
     `gh variable set SOURCE_PORT --body 12345`)
   - secret: `TF_VAR_DATABASE_PASSWORD`
   - environment `aws-prod` with yourself as required reviewer
4. After an apply, start the DMS task by hand. Terraform creates it stopped
   (see [RUNBOOK](RUNBOOK.md)).

## Useful commands
```bash
B=s3://tutoring-tfstate-yh-1345
aws s3 cp $B/deployments/latest.json -          # what is deployed
aws s3 ls $B/deployments/                       # deploy history
aws s3 cp $B/plans/<sha>/plan.txt -             # what a commit would change
```

## Cost
A few KB per plan or deploy in S3: about $0. Every apply that changes an
image builds and pushes it to ECR (about 2 GB in total, over the 500 MB free
tier), so run `terraform destroy` when you are done.
