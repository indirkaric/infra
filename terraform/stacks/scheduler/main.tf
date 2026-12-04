# Auto destroy of one environment (state key <project>/<env>/scheduler.tfstate in the env's bucket).
# Lives outside platform and the projects, so it survives the destroy it runs:
#   EventBridge Scheduler (auto_destroy.schedule)  -> CodeBuild <project>-<env>-destroy
#   budget over 100% (global SNS topic) -> Lambda  -> CodeBuild <project>-<env>-destroy
# CodeBuild runs `./infra.sh destroy -y` on infra/ as last uploaded by infra.sh (scheduler/infra.zip).
# envs/<env>/env.json: "auto_destroy": {"enabled", "schedule", "timezone", "on_budget"}.

variable "state_bucket" {
  description = "This environment's state bucket (holds scheduler/infra.zip)"
  type        = string
}

variable "global_state_bucket" {
  description = "Account-wide state bucket (the global stack's budget topic is read from it)"
  type        = string
}

variable "terraform_version" {
  type    = string
  default = "1.17.2"
}

module "config" {
  source = "../../modules/config"
  env    = var.env
}

data "aws_caller_identity" "current" {}

data "terraform_remote_state" "global" {
  backend = "s3"
  config = {
    bucket  = var.global_state_bucket
    key     = "${var.project}/global.tfstate"
    region  = var.region
    profile = var.aws_profile
  }
}

locals {
  name       = "${var.project}-${var.env}-destroy"
  account_id = data.aws_caller_identity.current.account_id
  auto = merge(
    { enabled = false, schedule = "cron(0 19 * * ? *)", timezone = "Europe/Sarajevo", on_budget = false },
    try(module.config.settings.auto_destroy, {})
  )
  budget_topic = try(data.terraform_remote_state.global.outputs.budget_topic_arn, "")
  source_key   = "scheduler/infra.zip"
}

# ---------------- CodeBuild: runs ./infra.sh destroy -y ----------------

data "aws_iam_policy_document" "codebuild_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "codebuild" {
  name               = local.name
  assume_role_policy = data.aws_iam_policy_document.codebuild_assume.json
}

# terraform destroy of a whole environment touches nearly every service (VPC, ECS, RDS, EFS,
# Cognito, Lambda, IAM, API Gateway, SSM, S3, logs); only this CodeBuild project can assume it.
resource "aws_iam_role_policy_attachment" "codebuild_admin" {
  role       = aws_iam_role.codebuild.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_cloudwatch_log_group" "codebuild" {
  name              = "/${var.project}/${var.env}/scheduler"
  retention_in_days = module.config.settings.log_retention_days
}

resource "aws_codebuild_project" "destroy" {
  name                   = local.name
  description            = "Destroys the ${var.env} environment (./infra.sh destroy -y)"
  service_role           = aws_iam_role.codebuild.arn
  build_timeout          = 60
  concurrent_build_limit = 1

  source {
    type     = "S3"
    location = "${var.state_bucket}/${local.source_key}"
    buildspec = yamlencode({
      version = "0.2"
      phases = {
        install = {
          commands = [
            "curl -fsSLo /tmp/tf.zip https://releases.hashicorp.com/terraform/${var.terraform_version}/terraform_${var.terraform_version}_linux_amd64.zip",
            "unzip -o -q /tmp/tf.zip -d /usr/local/bin",
            "terraform version",
          ]
        }
        build = {
          commands = ["chmod +x infra.sh", "AWS_PROFILE= ./infra.sh destroy -y"]
        }
      }
    })
  }

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "aws/codebuild/amazonlinux-x86_64-standard:5.0"

    environment_variable {
      name  = "ENV"
      value = var.env
    }
    environment_variable {
      name  = "INFRA_NO_GEN"
      value = "1"
    }
    environment_variable {
      name  = "TF_IN_AUTOMATION"
      value = "1"
    }
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.codebuild.name
    }
  }
}

# ---------------- nightly: EventBridge Scheduler -> codebuild:StartBuild ----------------

data "aws_iam_policy_document" "scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

data "aws_iam_policy_document" "start_build" {
  statement {
    actions   = ["codebuild:StartBuild"]
    resources = [aws_codebuild_project.destroy.arn]
  }
}

resource "aws_iam_role" "scheduler" {
  count              = local.auto.enabled ? 1 : 0
  name               = "${local.name}-schedule"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume.json
}

resource "aws_iam_role_policy" "scheduler" {
  count  = local.auto.enabled ? 1 : 0
  role   = aws_iam_role.scheduler[0].id
  policy = data.aws_iam_policy_document.start_build.json
}

resource "aws_scheduler_schedule" "destroy" {
  count                        = local.auto.enabled ? 1 : 0
  name                         = local.name
  description                  = "Destroy ${var.env} every day (${local.auto.schedule} ${local.auto.timezone})"
  schedule_expression          = local.auto.schedule
  schedule_expression_timezone = local.auto.timezone

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = "arn:aws:scheduler:::aws-sdk:codebuild:startBuild"
    role_arn = aws_iam_role.scheduler[0].arn
    input    = jsonencode({ ProjectName = aws_codebuild_project.destroy.name })

    retry_policy {
      maximum_retry_attempts = 2
    }
  }
}

# ---------------- over budget: SNS (global) -> Lambda -> codebuild:StartBuild ----------------

locals {
  on_budget = local.auto.on_budget && local.budget_topic != ""
}

data "archive_file" "budget" {
  count                   = local.on_budget ? 1 : 0
  type                    = "zip"
  output_path             = "${path.module}/.build/budget-destroy-${var.env}.zip"
  source_content_filename = "index.py"
  source_content          = <<-PY
    import os
    import boto3

    def handler(event, context):
        for r in event.get("Records", []):
            print("budget alert:", r["Sns"].get("Subject"), r["Sns"]["Message"][:1000])
        try:
            build = boto3.client("codebuild").start_build(projectName=os.environ["PROJECT"])
            print("started", build["build"]["id"])
        except Exception as e:  # concurrent_build_limit 1: a destroy is already running
            print("not started:", e)
  PY
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "budget_lambda" {
  count              = local.on_budget ? 1 : 0
  name               = "${local.name}-budget"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy" "budget_lambda" {
  count  = local.on_budget ? 1 : 0
  role   = aws_iam_role.budget_lambda[0].id
  policy = data.aws_iam_policy_document.start_build.json
}

resource "aws_iam_role_policy_attachment" "budget_lambda_logs" {
  count      = local.on_budget ? 1 : 0
  role       = aws_iam_role.budget_lambda[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_cloudwatch_log_group" "budget_lambda" {
  count             = local.on_budget ? 1 : 0
  name              = "/aws/lambda/${local.name}-budget"
  retention_in_days = module.config.settings.log_retention_days
}

resource "aws_lambda_function" "budget" {
  count            = local.on_budget ? 1 : 0
  function_name    = "${local.name}-budget"
  role             = aws_iam_role.budget_lambda[0].arn
  runtime          = "python3.13"
  handler          = "index.handler"
  filename         = data.archive_file.budget[0].output_path
  source_code_hash = data.archive_file.budget[0].output_base64sha256
  timeout          = 15

  environment {
    variables = { PROJECT = aws_codebuild_project.destroy.name }
  }

  depends_on = [aws_cloudwatch_log_group.budget_lambda]
}

resource "aws_lambda_permission" "budget" {
  count         = local.on_budget ? 1 : 0
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.budget[0].function_name
  principal     = "sns.amazonaws.com"
  source_arn    = local.budget_topic
}

resource "aws_sns_topic_subscription" "budget" {
  count     = local.on_budget ? 1 : 0
  topic_arn = local.budget_topic
  protocol  = "lambda"
  endpoint  = aws_lambda_function.budget[0].arn
}

output "codebuild_project" {
  value = aws_codebuild_project.destroy.name
}

output "schedule" {
  value = local.auto.enabled ? "${local.auto.schedule} ${local.auto.timezone}" : "off"
}

output "destroy_on_budget" {
  value = local.on_budget
}
