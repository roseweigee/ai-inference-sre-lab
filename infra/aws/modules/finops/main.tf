# FinOps guardrails for the lab:
#   - monthly budget scoped to this project's tag, with alerts on actual and forecasted spend
#   - activate the Project / Environment tags as cost allocation tags (so Cost Explorer can group by them)
#   - cost anomaly detection on the services this lab uses
# All resources are tagged by the provider's default_tags (Project, Environment, Owner, CostCenter).

resource "aws_ce_cost_allocation_tag" "tags" {
  # Account-wide setting. AWS only knows a tag key after a resource carrying it has been billed
  # (up to 24 h after the first apply), so activating earlier fails with "Tag keys not found".
  # First apply: false. A day later: activate_cost_allocation_tags = true and apply again.
  for_each = var.activate_cost_allocation_tags ? toset(var.cost_allocation_tags) : toset([])
  tag_key  = each.value
  status   = "Active"
}

resource "aws_budgets_budget" "monthly" {
  name         = "${var.name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:Project$%s", var.project_tag_value)] # TagKeyValue format: user:<key>$<value>
  }

  dynamic "notification" {
    for_each = var.actual_alert_percentages
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = var.alert_emails
    }
  }

  # forecast alert: warns early in the month, before the money is spent
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = var.alert_emails
  }
}

# An account may have only one DIMENSIONAL/SERVICE monitor, and new accounts get one from AWS
# automatically. So by default we attach our e-mail subscription to that existing monitor
# (anomaly_monitor_arn) instead of creating a second one.
resource "aws_ce_anomaly_monitor" "services" {
  count             = var.create_anomaly_monitor ? 1 : 0
  name              = "${var.name}-services"
  monitor_type      = "DIMENSIONAL"
  monitor_dimension = "SERVICE"
}

resource "aws_ce_anomaly_subscription" "email" {
  count            = var.create_anomaly_monitor || var.anomaly_monitor_arn != null ? 1 : 0
  name             = "${var.name}-anomalies"
  frequency        = "DAILY"
  monitor_arn_list = var.create_anomaly_monitor ? [aws_ce_anomaly_monitor.services[0].arn] : [var.anomaly_monitor_arn]

  subscriber {
    type    = "EMAIL"
    address = var.alert_emails[0]
  }

  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.anomaly_threshold_usd)]
    }
  }
}
