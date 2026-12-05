#!/usr/bin/env bash
# Imports the bootstrap resources that already exist in AWS into the current
# (local) bootstrap state. Used when the bucket/roles exist but
# s3://<state bucket>/bootstrap/terraform.tfstate does not ("adopt").
#
# Run from bootstrap/ after `terraform init` with backend.tf moved aside.
# Needs env STATE_BUCKET, TF_VAR_create_oidc_provider. Only reads AWS, so the
# read-only plan role is enough.
# Something that is not in AWS (e.g. a lifecycle rule never set, or the bucket
# itself) is skipped and shows up as "will be created" in the next plan.
set -uo pipefail

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
B="$STATE_BUCKET"
imports="
aws_s3_bucket.state|$B
aws_s3_bucket_ownership_controls.state|$B
aws_s3_bucket_public_access_block.state|$B
aws_s3_bucket_versioning.state|$B
aws_s3_bucket_server_side_encryption_configuration.state|$B
aws_s3_bucket_lifecycle_configuration.state|$B
aws_s3_bucket_policy.state|$B
aws_iam_role.github_deploy[0]|tutoring-github-deploy
aws_iam_role_policy_attachment.github_deploy_admin[0]|tutoring-github-deploy/arn:aws:iam::aws:policy/AdministratorAccess
aws_iam_role.github_plan[0]|tutoring-github-plan
aws_iam_role_policy_attachment.github_plan_readonly[0]|tutoring-github-plan/arn:aws:iam::aws:policy/ReadOnlyAccess
aws_iam_role_policy.github_plan_state[0]|tutoring-github-plan:state-lock-and-plans
"
if [ "${TF_VAR_create_oidc_provider:-true}" = true ]; then
  imports="$imports
aws_iam_openid_connect_provider.github[0]|arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com"
fi

echo "$imports" | while IFS='|' read -r addr id; do
  addr=$(echo "$addr" | xargs); [ -n "$addr" ] || continue
  if terraform import -no-color "$addr" "$id" > import.log 2>&1; then
    echo "imported  $addr"
  else
    echo "::warning::not imported: $addr ($id). The plan will show it as 'create'."
    grep -E 'Error|error' import.log | head -3
  fi
done
rm -f import.log
terraform state list
