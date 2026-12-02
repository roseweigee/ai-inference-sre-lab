variable "name" {
  type = string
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
