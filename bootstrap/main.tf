# =============================================================
# BOOTSTRAP: applied ONCE, before the main root, and never destroyed
# with the pipeline. Creates what the main root's backend needs:
#   - S3 bucket for Terraform state (versioned, encrypted, TLS-only, private)
#     layout:  tutoring-platform/terraform.tfstate (+ .tflock)  live state
#              plans/<time>_<sha>/             CI plan of a main commit (expires)
#              deployments/<time>_<sha>/       what CD applied + state snapshot
#              deployments/latest.json         last successful deploy
#   - GitHub OIDC provider + plan role (CI) + deploy role (CD), optional
#
# Why a separate root: the main root cannot own the bucket its own state
# lives in (terraform destroy would delete the state while writing it).
# Its own state is moved INTO the bucket after the first apply
# (backend.tf, key bootstrap/terraform.tfstate). Normally applied by
# .github/workflows/bootstrap.yml (one-time access keys, then OIDC everywhere).
# =============================================================

terraform {
  required_version = ">= 1.10.0" # S3 native lockfile (use_lockfile)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "TutoringPlatform"
      ManagedBy = "terraform-bootstrap"
    }
  }
}

# ---------- state bucket ----------
resource "aws_s3_bucket" "state" {
  bucket = var.state_bucket_name

  # never delete the state with a stray destroy; to remove it on purpose,
  # set this to false, empty all object versions, then destroy (docs/STATE.md)
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced" # no ACLs
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# every apply writes a new version -> a corrupted / wrong state can be rolled back
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

# the state holds the DB password (DMS endpoint) -> encrypted at rest
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

# keep old versions long enough to recover, but not forever (cost stays ~0)
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "old-state-versions"
    status = "Enabled"
    filter {}

    noncurrent_version_expiration {
      noncurrent_days           = var.noncurrent_version_days
      newer_noncurrent_versions = 20 # always keep the last 20 versions
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  rule {
    id     = "expire-saved-plans"
    status = "Enabled"
    filter {
      prefix = "plans/"
    }
    expiration {
      days = var.plan_retention_days
    }
  }

  rule {
    id     = "expire-deploy-archives"
    status = "Enabled"
    filter {
      prefix = "deployments/"
    }
    expiration {
      days = var.deployment_retention_days
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}

# encrypted transport only
resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.state]
}
