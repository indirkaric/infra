# Cost: no NAT gateway (~32 USD/month saved). Tasks sit in public subnets with a public IP only to
# pull images and reach AWS APIs; their security group accepts traffic from inside the VPC only,
# so a service (and its service-communication-id trust) is never reachable from the internet.
# RDS, EFS and the Lambda sit in isolated subnets without any internet route.

resource "aws_vpc" "this" {
  cidr_block           = local.cfg.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = local.name }
}

resource "aws_subnet" "public" {
  count                   = length(local.azs)
  vpc_id                  = aws_vpc.this.id
  availability_zone       = local.azs[count.index]
  cidr_block              = cidrsubnet(local.cfg.vpc_cidr, 8, count.index)
  map_public_ip_on_launch = false
  tags                    = { Name = "${local.name}-public-${local.azs[count.index]}" }
}

resource "aws_subnet" "isolated" {
  count             = length(local.azs)
  vpc_id            = aws_vpc.this.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(local.cfg.vpc_cidr, 8, 10 + count.index)
  tags              = { Name = "${local.name}-isolated-${local.azs[count.index]}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }
  tags = { Name = "${local.name}-public" }
}

resource "aws_route_table_association" "public" {
  count          = length(local.azs)
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "isolated" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${local.name}-isolated" }
}

resource "aws_route_table_association" "isolated" {
  count          = length(local.azs)
  subnet_id      = aws_subnet.isolated[count.index].id
  route_table_id = aws_route_table.isolated.id
}

# S3 gateway endpoint is free and keeps S3 traffic off the internet
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.public.id, aws_route_table.isolated.id]
}

# ---------- security groups ----------

# Java services: inbound only from inside the VPC (other services, API Gateway VPC link, Lambda)
resource "aws_security_group" "services" {
  name        = "${local.name}-services"
  description = "Java services, VPC-internal only"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "service ports from inside the VPC"
    from_port   = 50000
    to_port     = 50999
    protocol    = "tcp"
    cidr_blocks = [local.cfg.vpc_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "vpc_link" {
  name        = "${local.name}-vpc-link"
  description = "API Gateway VPC link"
  vpc_id      = aws_vpc.this.id

  egress {
    from_port   = 50000
    to_port     = 50999
    protocol    = "tcp"
    cidr_blocks = [local.cfg.vpc_cidr]
  }
}

resource "aws_security_group" "lambda" {
  name        = "${local.name}-lambda"
  description = "Cognito pre-token Lambda"
  vpc_id      = aws_vpc.this.id

  egress {
    from_port   = 50000
    to_port     = 50999
    protocol    = "tcp"
    cidr_blocks = [local.cfg.vpc_cidr]
  }
}

resource "aws_security_group" "data" {
  name        = "${local.name}-data"
  description = "Postgres, MongoDB, EFS"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "Postgres from services"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.services.id]
  }

  ingress {
    description     = "MongoDB from services"
    from_port       = 27017
    to_port         = 27017
    protocol        = "tcp"
    security_groups = [aws_security_group.services.id]
  }

  ingress {
    description = "EFS from the mongo task"
    from_port   = 2049
    to_port     = 2049
    protocol    = "tcp"
    self        = true
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# ---------- private DNS (Cloud Map) ----------

resource "aws_service_discovery_private_dns_namespace" "this" {
  name = local.namespace
  vpc  = aws_vpc.this.id
}

# database.factory.local -> RDS endpoint, so the jdbc url keeps the development alias.
# A Cloud Map service with a CNAME record: the namespace's hosted zone accepts no records of its own.
resource "aws_service_discovery_service" "database" {
  count = local.use_postgres ? 1 : 0
  name  = "database"

  dns_config {
    namespace_id   = aws_service_discovery_private_dns_namespace.this.id
    routing_policy = "WEIGHTED" # the only policy Cloud Map allows for CNAME records
    dns_records {
      type = "CNAME"
      ttl  = 60
    }
  }
}

resource "aws_service_discovery_instance" "database" {
  count       = local.use_postgres ? 1 : 0
  instance_id = "rds"
  service_id  = aws_service_discovery_service.database[0].id
  attributes = {
    AWS_INSTANCE_CNAME = aws_db_instance.pg[0].address
  }
}
