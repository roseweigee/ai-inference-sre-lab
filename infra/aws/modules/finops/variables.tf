variable "name" {
  type = string
}

variable "project_tag_value" {
  description = "Value of the Project tag that the budget filters on"
  type        = string
}

variable "monthly_budget_usd" {
  type = number
}

variable "alert_emails" {
  type = list(string)
  validation {
    condition     = length(var.alert_emails) > 0
    error_message = "At least one e-mail address is needed for budget alerts."
  }
}

variable "actual_alert_percentages" {
  type    = list(number)
  default = [50, 80, 100]
}

variable "anomaly_threshold_usd" {
  description = "Alert when an anomaly's total impact reaches this many USD"
  type        = number
  default     = 10
}

variable "cost_allocation_tags" {
  type    = list(string)
  default = ["Project", "Environment", "CostCenter"]
}

variable "owns_account_settings" {
  description = "Cost allocation tags and the SERVICE anomaly monitor are per account (one SERVICE monitor allowed): true in one environment only"
  type        = bool
  default     = true
}
