variable "name_prefix" { type = string }
variable "log_retention_days" { type = number }
variable "monthly_budget_usd" { type = number }
variable "budget_alert_email" { type = string }
variable "mandatory_tags" { type = map(string) }

resource "aws_cloudwatch_log_group" "platform" {
  name              = "/platform/${var.name_prefix}/apps"
  retention_in_days = var.log_retention_days
  tags              = var.mandatory_tags
}

resource "aws_sns_topic" "alerts" {
  name = "${var.name_prefix}-alerts"
  tags = var.mandatory_tags
}

resource "aws_budgets_budget" "monthly_cost" {
  name         = "${var.name_prefix}-monthly-budget"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.budget_alert_email]
  }
}

output "log_group_name" { value = aws_cloudwatch_log_group.platform.name }
output "alerts_topic_arn" { value = aws_sns_topic.alerts.arn }
