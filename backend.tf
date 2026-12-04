# Remote state: S3 bucket created by ./bootstrap (apply that first, once).
# Same backend for the DevPod and the CD workflow -> one source of truth.
#   use_lockfile: S3 native lock (<key>.tflock), no DynamoDB table needed;
#                 a second plan/apply waits/fails instead of corrupting state.
#   encrypt:      state contains the DB password (DMS endpoint).
# Backend blocks cannot use variables: keep bucket in sync with
# bootstrap/variables.tf -> state_bucket_name.
# Scenarios (first init, migrate, stuck lock, restore a version): docs/STATE.md
terraform {
  backend "s3" {
    bucket       = "tutoring-tfstate-yh-1345"
    key          = "tutoring-platform/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
