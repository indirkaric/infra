# CloudWatch for this environment: one dashboard (logs + metrics) and saved Logs Insights queries.
# Log groups (retention = log_retention_days of env.json):
#   /<project>/<env>/<service>       each project (created by its service stack)
#   /<project>/<env>/api-gateway     API Gateway access log (status, latency, auth errors)
#   /<project>/<env>/ops             MongoDB, db-init, sql tasks
#   /aws/lambda/<project>-<env>-pre-token
# The first 3 dashboards of an account are free; every further one is 3 USD/month.
# The platform stack is re-applied on deploy/add-service/remove-service, so the project list stays current.

locals {
  svc_names       = sort(keys(module.config.services))
  svc_log_groups  = [for s in local.svc_names : "/${var.project}/${var.env}/${s}"]
  api_log_group   = aws_cloudwatch_log_group.api.name
  ops_log_group   = aws_cloudwatch_log_group.ops.name
  pre_token_group = aws_cloudwatch_log_group.pre_token.name
  all_log_groups  = concat(local.svc_log_groups, [local.ops_log_group, local.pre_token_group])

  # Logs Insights "SOURCE 'a' | SOURCE 'b' | ..." prefix for dashboard log widgets
  src_all = join(" | ", [for g in local.all_log_groups : "SOURCE '${g}'"])
  src_api = "SOURCE '${local.api_log_group}'"

  q_errors   = "fields @timestamp, @log, @message | filter @message like /ERROR|Exception|WARN/ | sort @timestamp desc | limit 200"
  q_api_errs = "fields @timestamp, status, method, path, latency, integrationError, authError, user | filter status >= 400 | sort @timestamp desc | limit 200"
  q_api_slow = "stats count(*) as requests, avg(latency) as avg_ms, pct(latency, 95) as p95_ms, max(latency) as max_ms by path | sort requests desc | limit 50"
  q_svc_log  = "fields @timestamp, @message | sort @timestamp desc | limit 200"

  w  = 24 # dashboard grid width
  hw = 12

  header = [{
    type = "text", x = 0, y = 0, width = local.w, height = 2
    properties = {
      markdown = join("", [
        "## ${local.name}  \n",
        "API: `${local.cfg.enable_custom_domain ? "https://${local.api_host}" : aws_apigatewayv2_api.this.api_endpoint}` · ",
        "projects: ${join(", ", local.svc_names)} · ",
        "logs: `/${var.project}/${var.env}/<service>` · terminal: `cd infra/envs/${var.env} && ./infra logs <service> 15m -f`"
      ])
    }
  }]

  overview = [
    {
      type = "log", x = 0, y = 2, width = local.w, height = 8
      properties = {
        title = "Errors and warnings, all projects (${var.env})", region = var.region, view = "table"
        query = "${local.src_all} | ${local.q_errors}"
      }
    },
    {
      type = "metric", x = 0, y = 10, width = 8, height = 6
      properties = {
        title = "API requests / 4xx / 5xx", region = var.region, stat = "Sum", period = 300, view = "timeSeries"
        metrics = [
          ["AWS/ApiGateway", "Count", "ApiId", aws_apigatewayv2_api.this.id, "Stage", "$default"],
          [".", "4xx", ".", ".", ".", "."],
          [".", "5xx", ".", ".", ".", "."],
        ]
      }
    },
    {
      type = "metric", x = 8, y = 10, width = 8, height = 6
      properties = {
        title = "API latency (ms)", region = var.region, period = 300, view = "timeSeries"
        metrics = [
          ["AWS/ApiGateway", "Latency", "ApiId", aws_apigatewayv2_api.this.id, "Stage", "$default", { stat = "Average" }],
          ["...", { stat = "p95" }],
        ]
      }
    },
    {
      type = "metric", x = 16, y = 10, width = 8, height = 6
      properties = {
        title = "Login trigger (pre-token Lambda)", region = var.region, period = 300, view = "timeSeries"
        metrics = [
          ["AWS/Lambda", "Invocations", "FunctionName", aws_lambda_function.pre_token.function_name, { stat = "Sum" }],
          [".", "Errors", ".", ".", { stat = "Sum" }],
          [".", "Duration", ".", ".", { stat = "Maximum", yAxis = "right" }],
        ]
      }
    },
    {
      type = "log", x = 0, y = 16, width = local.w, height = 6
      properties = {
        title = "API Gateway: 4xx / 5xx requests", region = var.region, view = "table"
        query = "${local.src_api} | ${local.q_api_errs}"
      }
    },
    {
      type = "metric", x = 0, y = 22, width = local.hw, height = 6
      properties = {
        title = "ECS CPU % per project", region = var.region, stat = "Average", period = 300, view = "timeSeries"
        metrics = [for s in concat(local.svc_names, local.use_mongo ? ["mongodb"] : []) :
        ["AWS/ECS", "CPUUtilization", "ClusterName", aws_ecs_cluster.this.name, "ServiceName", s]]
      }
    },
    {
      type = "metric", x = local.hw, y = 22, width = local.hw, height = 6
      properties = {
        title = "ECS memory % per project", region = var.region, stat = "Average", period = 300, view = "timeSeries"
        metrics = [for s in concat(local.svc_names, local.use_mongo ? ["mongodb"] : []) :
        ["AWS/ECS", "MemoryUtilization", "ClusterName", aws_ecs_cluster.this.name, "ServiceName", s]]
      }
    },
  ]

  rds = [for w in [
    {
      type = "metric", x = 0, y = 28, width = local.hw, height = 6
      properties = {
        title = "RDS CPU % / connections", region = var.region, stat = "Average", period = 300, view = "timeSeries"
        metrics = [
          ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", local.name],
          [".", "DatabaseConnections", ".", ".", { yAxis = "right" }],
        ]
      }
    },
    {
      type = "metric", x = local.hw, y = 28, width = local.hw, height = 6
      properties = {
        title = "RDS free storage / memory (bytes)", region = var.region, stat = "Minimum", period = 300, view = "timeSeries"
        metrics = [
          ["AWS/RDS", "FreeStorageSpace", "DBInstanceIdentifier", local.name],
          [".", "FreeableMemory", ".", "."],
        ]
      }
    },
  ] : w if local.use_postgres]

  # one log widget per project, two per row
  per_service = [for i, s in local.svc_names : {
    type = "log", x = (i % 2) * local.hw, y = 34 + floor(i / 2) * 7, width = local.hw, height = 7
    properties = {
      title = "${s}: latest log lines", region = var.region, view = "table"
      query = "SOURCE '/${var.project}/${var.env}/${s}' | ${local.q_svc_log}"
    }
  }]
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = local.name
  dashboard_body = jsonencode({ widgets = concat(local.header, local.overview, local.rds, local.per_service) })
}

# ---------------- saved Logs Insights queries (CloudWatch > Logs Insights > Saved queries) ----------------

resource "aws_cloudwatch_query_definition" "errors" {
  name            = "${local.name}/errors (all projects)"
  log_group_names = local.all_log_groups
  query_string    = local.q_errors
}

resource "aws_cloudwatch_query_definition" "correlation" {
  name            = "${local.name}/one request by correlation-id"
  log_group_names = concat(local.svc_log_groups, [local.api_log_group])
  query_string    = "fields @timestamp, @log, @message | filter @message like /PUT-CORRELATION-ID-HERE/ | sort @timestamp asc | limit 500"
}

resource "aws_cloudwatch_query_definition" "api_errors" {
  name            = "${local.name}/api 4xx-5xx"
  log_group_names = [local.api_log_group]
  query_string    = local.q_api_errs
}

resource "aws_cloudwatch_query_definition" "api_latency" {
  name            = "${local.name}/api latency by path"
  log_group_names = [local.api_log_group]
  query_string    = local.q_api_slow
}

resource "aws_cloudwatch_query_definition" "service" {
  for_each        = toset(local.svc_names)
  name            = "${local.name}/${each.key}"
  log_group_names = ["/${var.project}/${var.env}/${each.key}"]
  query_string    = local.q_svc_log
}

output "dashboard_url" {
  value = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.this.dashboard_name}"
}

output "logs_insights_url" {
  value = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#logsV2:logs-insights"
}
