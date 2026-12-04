
resource "aws_security_group" "dms" {
  # destroy removes the rules first (else a rule referencing another SG can block the delete)
  revoke_rules_on_delete = true

  name        = "tutoring-pipeline-dms-sg"
  description = "Network access for tutoring pipeline DMS"
  vpc_id      = var.vpc_id

  egress {
    description = "Outbound connectivity for DMS"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name    = "tutoring-pipeline-dms-sg"
    Project = "TutoringPlatform"
  }
}
