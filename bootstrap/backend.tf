# Bootstrap state lives in the bucket it creates (key bootstrap/terraform.tfstate),
# so it survives a thrown-away GitHub runner or a rebuilt DevPod.
#
# First run (bucket does not exist yet): this file is moved aside, apply runs with
# a local state, then the file is put back and `terraform init -migrate-state`
# copies the state into S3. .github/workflows/bootstrap.yml does this; by hand:
#   mv backend.tf backend.tf.off && terraform init && terraform apply
#   mv backend.tf.off backend.tf && terraform init -migrate-state -force-copy
#   rm -f terraform.tfstate terraform.tfstate.backup
terraform {
  backend "s3" {
    bucket       = "tutoring-tfstate-yh-1345"
    key          = "bootstrap/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
