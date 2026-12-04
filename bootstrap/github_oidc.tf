# GitHub Actions -> AWS without stored keys (used by .github/workflows/cd.yml).
#
# Two roles, split by what the job may do:
#   tutoring-github-plan    CI plan job (main pushes + same-repo pull requests)
#                           ReadOnlyAccess + state lock + write plans/ in the state bucket.
#                           Cannot change AWS, so PR code never runs with write rights.
#   tutoring-github-deploy  CD apply job ONLY (sub = repo:<repo>:environment:aws-prod,
#                           i.e. after a reviewer approved it). AdministratorAccess.
#
# Only one OIDC provider per URL is allowed in an account: if it already
# exists, set create_oidc_provider = false (the role then looks it up).

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_github_deploy_role && var.create_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_deploy_role && !var.create_oidc_provider ? 1 : 0
  url   = "https://token.actions.githubusercontent.com"
}

locals {
  # repo part of the token's sub: "Owner@123/Repo@456" (with ids) or "Owner/Repo"
  repo_owner = split("/", var.github_repo)[0]
  repo_name  = split("/", var.github_repo)[1]
  sub_repo = (var.github_owner_id != "" && var.github_repo_id != ""
    ? "${local.repo_owner}@${var.github_owner_id}/${local.repo_name}@${var.github_repo_id}"
  : var.github_repo)

  oidc_provider_arn = var.create_github_deploy_role ? (
    var.create_oidc_provider
    ? aws_iam_openid_connect_provider.github[0].arn
    : data.aws_iam_openid_connect_provider.github[0].arn
  ) : null
}

resource "aws_iam_role" "github_deploy" {
  count                 = var.create_github_deploy_role ? 1 : 0
  name                  = "tutoring-github-deploy"
  max_session_duration  = 3600
  force_detach_policies = true

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = "repo:${local.sub_repo}:environment:aws-prod"
        }
      }
    }]
  })
}

# Terraform here creates IAM roles, VPC, DMS, ECS, ECR, Lambda, Glue, ... ->
# in practice it needs admin rights. The guard is the trust policy above
# (only the reviewer-approved aws-prod environment), not the permission set.
# Trade-off written down in docs/STATE.md.
resource "aws_iam_role_policy_attachment" "github_deploy_admin" {
  count      = var.create_github_deploy_role ? 1 : 0
  role       = aws_iam_role.github_deploy[0].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

# ---------- plan role (CI) ----------
resource "aws_iam_role" "github_plan" {
  count                 = var.create_github_deploy_role ? 1 : 0
  name                  = "tutoring-github-plan"
  max_session_duration  = 3600
  force_detach_policies = true

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = [
            "repo:${local.sub_repo}:ref:refs/heads/main",
            "repo:${local.sub_repo}:pull_request",
          ]
        }
      }
    }]
  })
}

# reads every resource for the refresh (and the state, which includes the DB password)
resource "aws_iam_role_policy_attachment" "github_plan_readonly" {
  count      = var.create_github_deploy_role ? 1 : 0
  role       = aws_iam_role.github_plan[0].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "github_plan_state" {
  count = var.create_github_deploy_role ? 1 : 0
  name  = "state-lock-and-plans"
  role  = aws_iam_role.github_plan[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "StateLock" # plan takes the S3 lockfile
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.state.arn}/${var.state_key}.tflock"
      },
      {
        Sid      = "StorePlans" # saved plans for CD
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${aws_s3_bucket.state.arn}/plans/*"
      },
    ]
  })
}
