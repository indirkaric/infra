# One Spring Boot service on ECS Fargate (Spot by default), registered in Cloud Map as
# <name>.<namespace> (A record for service-to-service calls, SRV record for API Gateway).

variable "name" { type = string }
variable "env_name" { type = string }
variable "region" { type = string }
variable "cluster_arn" { type = string }
variable "image" { type = string }
variable "port" { type = number }
variable "cpu" { type = number }
variable "memory" { type = number }
variable "spot" { type = bool }
variable "desired_count" { type = number }
variable "environment" { type = map(string) }
variable "secrets" { type = map(string) }
variable "subnet_ids" { type = list(string) }
variable "security_group_ids" { type = list(string) }
variable "namespace_id" { type = string }
variable "exec_role_arn" { type = string }
variable "log_retention_days" { type = number }
variable "extra_policy_json" {
  type    = string
  default = null
}
variable "attach_extra_policy" {
  description = "known at plan time, unlike the policy JSON"
  type        = bool
  default     = false
}
variable "health_path" {
  type    = string
  default = "/actuator/health"
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/${replace(var.env_name, "-", "/")}/${var.name}"
  retention_in_days = var.log_retention_days
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# Task role: what the application itself may call (S3 for document, ECS Exec for debugging)
resource "aws_iam_role" "task" {
  name               = "${var.env_name}-${var.name}-task"
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

resource "aws_iam_role_policy" "exec_command" {
  name = "ecs-exec"
  role = aws_iam_role.task.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel"
      ]
      Resource = "*"
    }]
  })
}

resource "aws_iam_role_policy" "extra" {
  count  = var.attach_extra_policy ? 1 : 0
  name   = "app"
  role   = aws_iam_role.task.id
  policy = var.extra_policy_json
}

resource "aws_service_discovery_service" "this" {
  name = var.name

  dns_config {
    namespace_id   = var.namespace_id
    routing_policy = "MULTIVALUE"
    dns_records {
      type = "A"
      ttl  = 10
    }
    dns_records {
      type = "SRV"
      ttl  = 10
    }
  }

  force_destroy = true
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.env_name}-${var.name}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.cpu
  memory                   = var.memory
  execution_role_arn       = var.exec_role_arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([{
    name         = var.name
    image        = var.image
    essential    = true
    portMappings = [{ containerPort = var.port, protocol = "tcp" }]
    environment  = [for k in sort(keys(var.environment)) : { name = k, value = var.environment[k] }]
    secrets      = [for k in sort(keys(var.secrets)) : { name = k, valueFrom = var.secrets[k] }]
    healthCheck = {
      command     = ["CMD-SHELL", "wget -q --spider http://localhost:${var.port}${var.health_path} || exit 1"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 180
    }
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.this.name
        awslogs-region        = var.region
        awslogs-stream-prefix = var.name
      }
    }
  }])
}

resource "aws_ecs_service" "this" {
  name                   = var.name
  cluster                = var.cluster_arn
  task_definition        = aws_ecs_task_definition.this.arn
  desired_count          = var.desired_count
  enable_execute_command = true
  propagate_tags         = "SERVICE"

  capacity_provider_strategy {
    capacity_provider = var.spot ? "FARGATE_SPOT" : "FARGATE"
    weight            = 1
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = var.security_group_ids
    assign_public_ip = true # image pull without a NAT gateway; the SG allows VPC traffic only
  }

  service_registries {
    registry_arn   = aws_service_discovery_service.this.arn
    container_name = var.name
    container_port = var.port
  }
}

output "discovery_arn" {
  value = aws_service_discovery_service.this.arn
}

output "service_name" {
  value = aws_ecs_service.this.name
}

output "task_role_arn" {
  value = aws_iam_role.task.arn
}

output "log_group" {
  value = aws_cloudwatch_log_group.this.name
}
