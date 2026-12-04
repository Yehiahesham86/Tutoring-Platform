output "state_bucket_name" {
  value = aws_s3_bucket.state.bucket
}

# -> GitHub repo variable AWS_DEPLOY_ROLE_ARN
output "github_deploy_role_arn" {
  value = var.create_github_deploy_role ? aws_iam_role.github_deploy[0].arn : null
}

# -> GitHub repo variable AWS_PLAN_ROLE_ARN
output "github_plan_role_arn" {
  value = var.create_github_deploy_role ? aws_iam_role.github_plan[0].arn : null
}
