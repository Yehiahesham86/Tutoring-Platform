provider "aws" {
  region = "us-east-1"
}

# Docker pushes the 3 images to ECR with a short-lived ECR login token.
# EPHEMERAL (Terraform >= 1.10): fetched again in every plan AND apply by
# whoever runs it, never written to tfplan or the state. A plain `data` source
# was read at plan time by the read-only CI role and saved in tfplan, so CD's
# apply pushed with the plan role's token -> "not authorized ecr:InitiateLayerUpload".
provider "docker" {
  registry_auth {
    address  = trimprefix(ephemeral.aws_ecr_authorization_token.ecr.proxy_endpoint, "https://")
    username = ephemeral.aws_ecr_authorization_token.ecr.user_name
    password = ephemeral.aws_ecr_authorization_token.ecr.password
  }
}

ephemeral "aws_ecr_authorization_token" "ecr" {}
