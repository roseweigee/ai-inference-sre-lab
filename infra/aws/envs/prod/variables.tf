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
  default = 400
}

variable "gpu_agent_count" {
  description = "0 until the AWS 'G and VT' vCPU quota is approved"
  type        = number
  default     = 0
}

variable "client_cidrs" {
  description = "Networks allowed to call the endpoint (e.g. office / partner ranges)"
  type        = list(string)
}

variable "create_load_balancer" {
  description = "Set false while AWS has not enabled load balancers for a new account (endpoint becomes nginx-1 directly)"
  type        = bool
  default     = true
}
