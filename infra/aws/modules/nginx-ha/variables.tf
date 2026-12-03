variable "name" {
  type = string
}

variable "short_name" {
  description = "Short prefix for names AWS limits to 32 characters (load balancer, target groups)"
  type        = string
  validation {
    condition     = length(var.short_name) <= 24
    error_message = "short_name must be 24 characters or fewer (suffixes like -tg-443 are added)."
  }
}

variable "vpc_id" {
  type = string
}

variable "vpc_cidr" {
  type = string
}

variable "subnet_ids" {
  description = "One subnet per AZ; instances are spread across them"
  type        = list(string)
}

variable "key_name" {
  type = string
}

variable "admin_cidrs" {
  type = list(string)
}

variable "allowed_client_cidrs" {
  description = "Who may call the inference endpoint through the NLB"
  type        = list(string)
}

variable "instance_count" {
  type    = number
  default = 2
}

variable "instance_type" {
  description = "Graviton (ARM): cheaper per request than x86 for a proxy; inference stays on AMD"
  type        = string
  default     = "t4g.small"
}

variable "create_load_balancer" {
  description = "false: no NLB, clients call an NGINX instance directly (new AWS accounts may need Support to enable load balancers)"
  type        = bool
  default     = true
}
