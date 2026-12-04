#lambda role for glue catalog access and s3 access
resource "aws_iam_role" "lambda_role" {
  # destroy also detaches policies attached outside Terraform
  force_detach_policies = true

  name = "tutoring-catalog-manager-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"

    Statement = [{
      Effect = "Allow"

      Principal = {
        Service = "lambda.amazonaws.com"
      }

      Action = "sts:AssumeRole"
    }]
  })
}

#access to s3 bucket
resource "aws_iam_role_policy" "s3_read" {
  name = "tutoring-catalog-manager-s3-read"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Effect = "Allow"

        Action = [
          "s3:ListBucket"
        ]

        Resource = var.raw_bucket_arn
      },
      {
        Effect = "Allow"

        Action = [
          "s3:GetObject"
        ]

        Resource = "${var.raw_bucket_arn}/${var.raw_prefix}${var.source_schema}/*"
      }
    ]
  })
}

#access to glue catalog
data "aws_caller_identity" "current" {}

resource "aws_iam_role_policy" "glue_catalog_access" {
  name = "tutoring-catalog-manager-glue"
  role = aws_iam_role.lambda_role.id

  policy = jsonencode({
    Version = "2012-10-17"

    Statement = [
      {
        Effect = "Allow"

        Action = [
          "glue:GetDatabase",
          "glue:GetTable",
          "glue:CreateTable",
          "glue:UpdateTable",
          "glue:GetPartitions",
          "glue:CreatePartition",
          "glue:BatchCreatePartition",
          "glue:BatchGetPartition"
        ]

        Resource = [
          "arn:aws:glue:${var.aws_region}:${data.aws_caller_identity.current.account_id}:catalog",
          "arn:aws:glue:${var.aws_region}:${data.aws_caller_identity.current.account_id}:database/${var.raw_database_name}",
          "arn:aws:glue:${var.aws_region}:${data.aws_caller_identity.current.account_id}:table/${var.raw_database_name}/*"
        ]
      }
    ]
  })
}