
resource "aws_dms_replication_subnet_group" "tutoring" {
  replication_subnet_group_id          = "tutoring-pipeline-dms-subnets"
  replication_subnet_group_description = "Subnets for tutoring pipeline DMS"

  subnet_ids = var.public_subnet_ids

  tags = {
    Name    = "tutoring-pipeline-dms-subnets"
    Project = "TutoringPlatform"
  }
}

resource "aws_dms_replication_instance" "tutoring" {
  replication_instance_id    = "tutoring-pipeline-dms"
  replication_instance_class = var.replication_instance_class
  allocated_storage          = var.allocated_storage

  publicly_accessible = true

  vpc_security_group_ids = [
    aws_security_group.dms.id
  ]

  replication_subnet_group_id = aws_dms_replication_subnet_group.tutoring.id

  apply_immediately = true

  tags = {
    Name    = "tutoring-pipeline-dms"
    Project = "TutoringPlatform"
  }
}

