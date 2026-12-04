resource "aws_vpc" "tutoring_pipeline" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name    = "tutoring-pipeline-vpc"
    Project = "TutoringPlatform"
  }
}

resource "aws_internet_gateway" "tutoring_pipeline" {
  vpc_id = aws_vpc.tutoring_pipeline.id

  tags = {
    Name = "tutoring-pipeline-igw"
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_subnet" "public_a" {
  vpc_id                  = aws_vpc.tutoring_pipeline.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true

  tags = {
    Name = "tutoring-pipeline-public-a"
  }
}

resource "aws_subnet" "public_b" {
  vpc_id                  = aws_vpc.tutoring_pipeline.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = data.aws_availability_zones.available.names[1]
  map_public_ip_on_launch = true

  tags = {
    Name = "tutoring-pipeline-public-b"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.tutoring_pipeline.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.tutoring_pipeline.id
  }

  tags = {
    Name = "tutoring-pipeline-public-rt"
  }
}

resource "aws_route_table_association" "public_a" {
  subnet_id      = aws_subnet.public_a.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "public_b" {
  subnet_id      = aws_subnet.public_b.id
  route_table_id = aws_route_table.public.id
}
