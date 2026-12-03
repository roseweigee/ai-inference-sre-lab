variable "region" {
  type    = string
  default = "ap-northeast-1"
}

variable "owner" {
  type    = string
  default = "rhosyn-wei"
}

variable "admin_cidrs" {
  description = "Your public IP: curl -s https://checkip.amazonaws.com → [\"x.x.x.x/32\"]"
  type        = list(string)
  validation {
    condition     = alltrue([for c in var.admin_cidrs : can(cidrnetmask(c)) && c != "0.0.0.0/0"])
    error_message = "Use real CIDRs; 0.0.0.0/0 would expose SSH and the Kubernetes API to the Internet."
  }
}

variable "ssh_public_key" {
  description = "Contents of ~/.ssh/id_ed25519.pub"
  type        = string
}

variable "alert_emails" {
  type = list(string)
}

variable "monthly_budget_usd" {
  type    = number
  default = 50
}

variable "gpu_agent_count" {
  description = "0 until the AWS 'G and VT' vCPU quota is approved"
  type        = number
  default     = 0
}

variable "create_load_balancer" {
  description = "Set false while AWS has not enabled load balancers for a new account (endpoint becomes nginx-1 directly)"
  type        = bool
  default     = true
}

variable "activate_cost_allocation_tags" {
  description = "true about a day after the first apply (AWS must have billed a tagged resource first)"
  type        = bool
  default     = false
}

variable "anomaly_monitor_arn" {
  description = "ARN of the account's existing SERVICE anomaly monitor (aws ce get-anomaly-monitors); null = no subscription"
  type        = string
  default     = null
}
