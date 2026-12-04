# Account-wide monthly cost budget (infra/account.json). It counts usage before credits, so the
# alerts fire while the Free plan credits are being used up. Emails at every percent in
# budget_alert_percents and when the month's forecast passes 100%; at 100% actual it also publishes
# to the SNS topic below, where every environment with auto_destroy.on_budget starts its destroy job.

locals {
  account_cfg = merge(
    { budget_monthly_usd = 20, budget_alert_emails = [], budget_alert_percents = [50, 80, 100] },
    jsondecode(file("${path.module}/../../../account.json"))
  )
}

data "aws_caller_identity" "current" {}

resource "aws_sns_topic" "budget_exceeded" {
  name = "${var.project}-budget-exceeded"
}

data "aws_iam_policy_document" "budget_publish" {
  statement {
    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.budget_exceeded.arn]
    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "budget_exceeded" {
  arn    = aws_sns_topic.budget_exceeded.arn
  policy = data.aws_iam_policy_document.budget_publish.json
}

resource "aws_budgets_budget" "monthly" {
  name         = "${var.project}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(local.account_cfg.budget_monthly_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_types {
    include_credit = false # usage that eats the credits, not the (zero) bill after them
    include_refund = false
  }

  dynamic "notification" {
    for_each = toset(local.account_cfg.budget_alert_percents)
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = local.account_cfg.budget_alert_emails
      subscriber_sns_topic_arns  = notification.value >= 100 ? [aws_sns_topic.budget_exceeded.arn] : []
    }
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = local.account_cfg.budget_alert_emails
  }

  depends_on = [aws_sns_topic_policy.budget_exceeded]
}

output "budget_topic_arn" {
  value = aws_sns_topic.budget_exceeded.arn
}

output "budget_monthly_usd" {
  value = local.account_cfg.budget_monthly_usd
}
