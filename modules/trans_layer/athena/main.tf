
resource "aws_athena_workgroup" "tutoring_pipeline" {
  name        = "tutoring-pipeline-workgroup"
  description = "Athena workgroup for the tutoring data lake"
  state       = "ENABLED"

  # destroy deletes the workgroup even with saved queries / query history in it
  force_destroy = true

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true

    engine_version {
      selected_engine_version = "Athena engine version 3"
    }

    result_configuration {
      output_location = "s3://${var.bronze_bucket_name}/${var.athena_results_prefix}"
    }
  }

  tags = {
    Project = "TutoringPlatform"
    Layer   = "Analytics"
  }
}
