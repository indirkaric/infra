# ---------------- Postgres (RDS, one instance, one database + role per service) ----------------
# db.t4g.micro single-AZ: the cheapest managed Postgres (free-tier eligible).
# Databases and roles are created by each project's db-init task (service stack).

resource "random_password" "pg_master" {
  count   = local.use_postgres ? 1 : 0
  length  = 32
  special = false
}

resource "aws_ssm_parameter" "pg_master" {
  count = local.use_postgres ? 1 : 0
  name  = "${local.ssm_prefix}/pg/master/password"
  type  = "SecureString"
  value = random_password.pg_master[0].result
}

resource "aws_db_subnet_group" "pg" {
  count      = local.use_postgres ? 1 : 0
  name       = local.name
  subnet_ids = aws_subnet.isolated[*].id
}

resource "aws_db_instance" "pg" {
  count                        = local.use_postgres ? 1 : 0
  identifier                   = local.name
  engine                       = "postgres"
  engine_version               = "16"
  instance_class               = local.cfg.rds_instance_class
  allocated_storage            = local.cfg.rds_storage_gb
  storage_type                 = "gp3"
  storage_encrypted            = true
  username                     = "postgres"
  password                     = random_password.pg_master[0].result
  db_subnet_group_name         = aws_db_subnet_group.pg[0].name
  vpc_security_group_ids       = [aws_security_group.data.id]
  publicly_accessible          = false
  multi_az                     = false
  backup_retention_period      = 1
  skip_final_snapshot          = true
  deletion_protection          = false
  apply_immediately            = true
  auto_minor_version_upgrade   = true
  performance_insights_enabled = false
}

# psql with the master password, for `infra.sh sql <db> "<sql>"` (command override).
# The per-project db-init tasks (CREATE ROLE / DATABASE) live in the service stacks.
resource "aws_ecs_task_definition" "psql" {
  count                    = local.use_postgres ? 1 : 0
  family                   = "${local.name}-psql"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.exec.arn

  container_definitions = jsonencode([{
    name        = "psql"
    image       = "postgres:16-alpine"
    essential   = true
    command     = ["sh", "-c", "echo usage: infra.sh sql"]
    environment = [{ name = "PGHOST", value = aws_db_instance.pg[0].address }]
    secrets     = [{ name = "PG_MASTER", valueFrom = aws_ssm_parameter.pg_master[0].arn }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.ops.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "sql"
      }
    }
  }])
}

# ---------------- MongoDB (one Fargate task + EFS; DocumentDB starts at ~60 USD/month) ----------------

resource "random_password" "mongo_root" {
  count   = local.use_mongo ? 1 : 0
  length  = 32
  special = false
}

resource "aws_ssm_parameter" "mongo_root" {
  count = local.use_mongo ? 1 : 0
  name  = "${local.ssm_prefix}/mongo/root/password"
  type  = "SecureString"
  value = random_password.mongo_root[0].result
}

resource "aws_efs_file_system" "mongo" {
  count            = local.use_mongo ? 1 : 0
  encrypted        = true
  performance_mode = "generalPurpose"
  throughput_mode  = "bursting"
  tags             = { Name = "${local.name}-mongo" }

  lifecycle_policy {
    transition_to_ia = "AFTER_30_DAYS"
  }
}

resource "aws_efs_mount_target" "mongo" {
  count           = local.use_mongo ? length(local.azs) : 0
  file_system_id  = aws_efs_file_system.mongo[0].id
  subnet_id       = aws_subnet.isolated[count.index].id
  security_groups = [aws_security_group.data.id]
}

resource "aws_efs_access_point" "mongo" {
  count          = local.use_mongo ? 1 : 0
  file_system_id = aws_efs_file_system.mongo[0].id
  root_directory {
    path = "/mongo"
    creation_info {
      owner_uid   = 999
      owner_gid   = 999
      permissions = "0755"
    }
  }
}

resource "aws_service_discovery_service" "mongo" {
  count = local.use_mongo ? 1 : 0
  name  = "mongodb"
  dns_config {
    namespace_id   = aws_service_discovery_private_dns_namespace.this.id
    routing_policy = "MULTIVALUE"
    dns_records {
      type = "A"
      ttl  = 10
    }
  }
  force_destroy = true
}

resource "aws_ecs_task_definition" "mongo" {
  count                    = local.use_mongo ? 1 : 0
  family                   = "${local.name}-mongodb"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 1024
  execution_role_arn       = aws_iam_role.exec.arn

  volume {
    name = "data"
    efs_volume_configuration {
      file_system_id     = aws_efs_file_system.mongo[0].id
      transit_encryption = "ENABLED"
      authorization_config {
        access_point_id = aws_efs_access_point.mongo[0].id
      }
    }
  }

  container_definitions = jsonencode([{
    name         = "mongodb"
    image        = local.cfg.mongo_image
    essential    = true
    command      = ["mongod", "--bind_ip_all", "--wiredTigerCacheSizeGB", "0.25"]
    portMappings = [{ containerPort = 27017, protocol = "tcp" }]
    environment  = [{ name = "MONGO_INITDB_ROOT_USERNAME", value = "root" }]
    secrets      = [{ name = "MONGO_INITDB_ROOT_PASSWORD", valueFrom = aws_ssm_parameter.mongo_root[0].arn }]
    mountPoints  = [{ sourceVolume = "data", containerPath = "/data/db" }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.ops.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "mongodb"
      }
    }
  }])
}

resource "aws_ecs_service" "mongo" {
  count           = local.use_mongo ? 1 : 0
  name            = "mongodb"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.mongo[0].arn
  desired_count   = local.cfg.running ? 1 : 0
  launch_type     = "FARGATE" # not Spot: a database should not be interrupted

  # one writer on the EFS volume at a time
  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.data.id]
    assign_public_ip = true # image pull without a NAT gateway; no inbound from outside the VPC
  }

  service_registries {
    registry_arn = aws_service_discovery_service.mongo[0].arn
  }

  depends_on = [aws_efs_mount_target.mongo]
}
