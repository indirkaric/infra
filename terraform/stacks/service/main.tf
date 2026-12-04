# One project (identity, profile, document, ...) in one environment.
# State key <project>/<env>/services/<service>.tfstate, so deploying or removing one project never
# touches another. Builds on the environment's platform stack (remote state) and the global ECR.

variable "service" {
  description = "Project name: key in services.json, folder ../<service>"
  type        = string
}

variable "state_bucket" {
  description = "Terraform state bucket (the platform state is read from it)"
  type        = string
}

module "config" {
  source = "../../modules/config"
  env    = var.env
}

data "terraform_remote_state" "platform" {
  backend = "s3"
  config = {
    bucket  = var.state_bucket
    key     = "${var.project}/${var.env}/platform.tfstate"
    region  = var.region
    profile = var.aws_profile
  }
}

data "aws_caller_identity" "current" {}

data "aws_ecr_repository" "this" {
  name = "${var.project}/${var.service}"
}

locals {
  cfg        = module.config.settings
  p          = data.terraform_remote_state.platform.outputs
  svc        = module.config.services[var.service] # fails when envs/<env>/services/<service>.json is missing
  gen        = module.config.generated[var.service]
  account_id = data.aws_caller_identity.current.account_id

  pg_dbs    = { for d in local.gen.postgres : d.db => d.user } # a database belongs to one project
  mongo_dbs = toset(local.gen.mongo)
  use_s3    = local.gen.s3

  # application.yaml tokens -> this environment's values
  environment = merge(
    {
      for k, v in local.gen.env : k => replace(replace(replace(replace(replace(v,
        "{{DB_HOST}}", "database.${local.p.namespace}"),
        "{{NAMESPACE}}", local.p.namespace),
        "{{COGNITO_ISSUER}}", local.p.cognito_issuer),
        "{{AWS_REGION}}", var.region),
      "{{S3_BUCKET}}", local.use_s3 ? aws_s3_bucket.this[0].bucket : "")
    },
    {
      JAVA_TOOL_OPTIONS = "-XX:MaxRAMPercentage=75"
      # Swagger behind API Gateway: X-Forwarded-Prefix + the environment's domain as server
      SERVER_FORWARDHEADERSSTRATEGY = "framework"
      OPENAPI_SERVERURL             = local.p.api_url
    },
    local.svc.env
  )

  secrets = {
    for k, ref in local.gen.secrets : k => (
      startswith(ref, "pg:")
      ? aws_ssm_parameter.pg_password[trimprefix(ref, "pg:")].arn
      : aws_ssm_parameter.mongo_uri[trimprefix(ref, "mongo:")].arn
    )
  }
}

# ---------------- Postgres: password + db-init task (CREATE ROLE / DATABASE, idempotent) ----------------

resource "random_password" "pg" {
  for_each = local.pg_dbs
  length   = 32
  special  = false
}

resource "aws_ssm_parameter" "pg_password" {
  for_each = local.pg_dbs
  name     = "${local.p.ssm_prefix}/pg/${each.key}/password"
  type     = "SecureString"
  value    = random_password.pg[each.key].result
}

locals {
  pg_init_script = join("\n", concat(
    ["set -e", "export PGPASSWORD=\"$PG_MASTER\""],
    flatten([for db, user in local.pg_dbs : [
      "echo \"-- ${db}\"",
      "psql -v ON_ERROR_STOP=1 -h \"$PGHOST\" -U postgres -d postgres <<SQL",
      "DO \\$\\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${user}') THEN CREATE ROLE ${user} LOGIN; END IF; END \\$\\$;",
      "ALTER ROLE ${user} WITH LOGIN PASSWORD '$PW_${upper(db)}';",
      "GRANT ${user} TO postgres;",
      "SELECT 'CREATE DATABASE ${db} OWNER ${user}' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${db}')\\gexec",
      "SQL",
    ]]),
    ["echo done"]
  ))
}

resource "aws_ecs_task_definition" "db_init" {
  count                    = length(local.pg_dbs) > 0 ? 1 : 0
  family                   = "${local.p.name}-${var.service}-db-init"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = local.p.exec_role_arn

  container_definitions = jsonencode([{
    name        = "psql"
    image       = "postgres:16-alpine"
    essential   = true
    command     = ["sh", "-c", local.pg_init_script]
    environment = [{ name = "PGHOST", value = local.p.rds_address }]
    secrets = concat(
      [{ name = "PG_MASTER", valueFrom = local.p.pg_master_ssm_arn }],
      [for db, _ in local.pg_dbs : { name = "PW_${upper(db)}", valueFrom = aws_ssm_parameter.pg_password[db].arn }]
    )
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = local.p.ops_log_group
        awslogs-region        = var.region
        awslogs-stream-prefix = "db-init-${var.service}"
      }
    }
  }])
}

# ---------------- MongoDB: connection uri per database ----------------

data "aws_ssm_parameter" "mongo_root" {
  count           = length(local.mongo_dbs) > 0 ? 1 : 0
  name            = local.p.mongo_root_ssm_name
  with_decryption = true
}

resource "aws_ssm_parameter" "mongo_uri" {
  for_each = local.mongo_dbs
  name     = "${local.p.ssm_prefix}/mongo/${each.key}/uri"
  type     = "SecureString"
  value    = "mongodb://root:${data.aws_ssm_parameter.mongo_root[0].value}@mongodb.${local.p.namespace}:27017/${each.key}?authSource=admin"
}

# ---------------- S3: one private bucket when application.yaml has storage.bucket ----------------

resource "aws_s3_bucket" "this" {
  count         = local.use_s3 ? 1 : 0
  bucket        = "${local.p.name}-${var.service}-${local.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "this" {
  count                   = local.use_s3 ? 1 : 0
  bucket                  = aws_s3_bucket.this[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  count  = local.use_s3 ? 1 : 0
  bucket = aws_s3_bucket.this[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_cors_configuration" "this" {
  count  = local.use_s3 ? 1 : 0
  bucket = aws_s3_bucket.this[0].id
  cors_rule {
    allowed_methods = ["GET", "PUT"]
    allowed_origins = local.cfg.cors_allow_origins
    allowed_headers = ["*"]
    max_age_seconds = 3000
  }
}

# Task role policy: the service's own bucket only
data "aws_iam_policy_document" "s3" {
  count = local.use_s3 ? 1 : 0
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.this[0].arn]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:GetObjectTagging", "s3:PutObjectTagging"]
    resources = ["${aws_s3_bucket.this[0].arn}/*"]
  }
}

# ---------------- ECS service ----------------

module "service" {
  source = "../../modules/service"

  name                = var.service
  env_name            = local.p.name
  region              = var.region
  cluster_arn         = local.p.cluster_arn
  image               = "${data.aws_ecr_repository.this.repository_url}:${local.svc.image_tag != "" ? local.svc.image_tag : "latest"}"
  port                = local.svc.port
  cpu                 = local.svc.cpu
  memory              = local.svc.memory
  spot                = local.svc.spot
  desired_count       = local.cfg.running && local.svc.image_tag != "" ? local.svc.count : 0
  environment         = local.environment
  secrets             = local.secrets
  subnet_ids          = local.p.public_subnets
  security_group_ids  = [local.p.services_security_group]
  namespace_id        = local.p.namespace_id
  exec_role_arn       = local.p.exec_role_arn
  attach_extra_policy = local.use_s3
  extra_policy_json   = local.use_s3 ? data.aws_iam_policy_document.s3[0].json : null
  log_retention_days  = local.cfg.log_retention_days
}

# ---------------- API Gateway route (public projects) ----------------

resource "aws_apigatewayv2_integration" "this" {
  count                = local.svc.public ? 1 : 0
  api_id               = local.p.api_id
  integration_type     = "HTTP_PROXY"
  integration_method   = "ANY"
  connection_type      = "VPC_LINK"
  connection_id        = local.p.vpc_link_id
  integration_uri      = module.service.discovery_arn
  timeout_milliseconds = 29000

  # internal trust headers only ever come from inside the VPC
  request_parameters = {
    "remove:header.service-communication-id" = "''"
    "remove:header.user-id"                  = "''"
  }
}

resource "aws_apigatewayv2_route" "this" {
  count              = local.svc.public ? 1 : 0
  api_id             = local.p.api_id
  route_key          = "ANY /${var.service}/{proxy+}"
  target             = "integrations/${aws_apigatewayv2_integration.this[0].id}"
  authorization_type = "JWT"
  authorizer_id      = local.p.authorizer_id
}

# ---------------- Swagger + actuator without a token (public_docs, default true) ----------------
# The services serve them at /swagger-ui, /v3/api-docs and /actuator (no project prefix). The gateway
# maps /<service>/... to those paths and sends X-Forwarded-Prefix, so springdoc (forward headers
# strategy "framework") builds /<service>/v3/api-docs links. Which actuator endpoints answer is
# still decided by the service (Spring Security lets only /actuator/health through).

locals {
  docs_routes = local.cfg.public_docs && local.svc.public ? {
    swagger_ui = { route = "/swagger-ui/{proxy+}", path = "/swagger-ui/$request.path.proxy", prefix = true }
    api_docs   = { route = "/v3/api-docs", path = "/v3/api-docs", prefix = true }
    api_docs_x = { route = "/v3/api-docs/{proxy+}", path = "/v3/api-docs/$request.path.proxy", prefix = true }
    actuator   = { route = "/actuator/{proxy+}", path = "/actuator/$request.path.proxy", prefix = false }
  } : {}
}

resource "aws_apigatewayv2_integration" "docs" {
  for_each             = local.docs_routes
  api_id               = local.p.api_id
  integration_type     = "HTTP_PROXY"
  integration_method   = "GET"
  connection_type      = "VPC_LINK"
  connection_id        = local.p.vpc_link_id
  integration_uri      = module.service.discovery_arn
  timeout_milliseconds = 29000

  request_parameters = merge(
    {
      "overwrite:path"                         = each.value.path
      "remove:header.service-communication-id" = "''"
      "remove:header.user-id"                  = "''"
    },
    each.value.prefix ? { "overwrite:header.x-forwarded-prefix" = "/${var.service}" } : {}
  )
}

resource "aws_apigatewayv2_route" "docs" {
  for_each           = local.docs_routes
  api_id             = local.p.api_id
  route_key          = "GET /${var.service}${each.value.route}"
  target             = "integrations/${aws_apigatewayv2_integration.docs[each.key].id}"
  authorization_type = "NONE"
}

# ---------------- outputs ----------------

output "service_name" {
  value = module.service.service_name
}

output "log_group" {
  value = module.service.log_group
}

output "swagger" {
  value = length(local.docs_routes) > 0 ? "${local.p.api_url}/${var.service}/swagger-ui/index.html" : ""
}

output "image" {
  value = "${data.aws_ecr_repository.this.repository_url}:${local.svc.image_tag}"
}

output "url" {
  value = local.svc.public ? "${local.p.api_url}/${var.service}/" : "(private) http://${var.service}.${local.p.namespace}:${local.svc.port}"
}

output "bucket" {
  value = local.use_s3 ? aws_s3_bucket.this[0].bucket : ""
}

output "postgres_databases" {
  value = local.pg_dbs
}

output "db_init_task" {
  value = length(local.pg_dbs) > 0 ? aws_ecs_task_definition.db_init[0].family : ""
}
