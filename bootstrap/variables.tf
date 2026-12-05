variable "aws_region" {
  description = "Region of the state bucket (same as the pipeline)"
  type        = string
  default     = "us-east-1"
}

# Must match bucket in ../backend.tf (backend blocks cannot read variables)
variable "state_bucket_name" {
  description = "Globally unique S3 bucket for Terraform state"
  type        = string
  default     = "tutoring-tfstate-yh-1345"
}

# Must match key in ../backend.tf
variable "state_key" {
  description = "Object key of the main root's state"
  type        = string
  default     = "tutoring-platform/terraform.tfstate"
}

variable "plan_retention_days" {
  description = "Days a saved CI plan (plans/<time>_<sha>/) is kept; older plans are stale anyway"
  type        = number
  default     = 30
}

variable "deployment_retention_days" {
  description = "Days a deploy archive (deployments/<time>_<sha>/) is kept"
  type        = number
  default     = 365
}

variable "noncurrent_version_days" {
  description = "Days an old state version is kept (the newest 20 are always kept)"
  type        = number
  default     = 90
}

variable "create_github_deploy_role" {
  description = "Create the GitHub OIDC roles (CI plan role + CD deploy role)"
  type        = bool
  default     = true
}

variable "create_oidc_provider" {
  description = "false if the account already has the token.actions.githubusercontent.com provider"
  type        = bool
  default     = true
}

variable "github_repo" {
  description = "owner/name of the repo allowed to deploy"
  type        = string
  default     = "Yehiahesham86/Tutoring-Platform"
}

# This repo's OIDC tokens carry immutable IDs in `sub`:
#   repo:<owner>@<owner_id>/<repo>@<repo_id>:...
# (seen in the CD log 2026-12-04). A re-created repo or account with the same
# name gets new IDs, so it can't assume the roles. The IDs are public, not secrets
# (gh api repos/<owner>/<repo> --jq '.owner.id, .id').
# Set both to "" to trust the plain repo:<owner>/<repo>:... format instead.
variable "github_owner_id" {
  description = "numeric GitHub user/org id of the repo owner (in the OIDC sub)"
  type        = string
  default     = "108961270"
}

variable "github_repo_id" {
  description = "numeric GitHub repository id (in the OIDC sub)"
  type        = string
  default     = "1440568471"
}
