# BEFORE: this block was copied into every folder.
# AFTER:  written once, here in the root.
terraform {
  required_version = ">= 1.10.0" # S3 backend use_lockfile (backend.tf)

  required_providers {
    aws = {
      source = "hashicorp/aws"
    }

    docker = {
      source = "kreuzwerker/docker"
    }

    archive = {
      source = "hashicorp/archive"
    }
  }
}
