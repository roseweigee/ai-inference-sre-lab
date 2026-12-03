variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  type = list(string)
}

variable "admin_cidrs" {
  description = "Your public IP as x.x.x.x/32 (SSH and Kubernetes API)"
  type        = list(string)
}

variable "ssh_public_key" {
  type = string
}

variable "server_instance_type" {
  description = "Control plane + monitoring stack"
  type        = string
  default     = "m7a.xlarge" # 4 vCPU / 16 GiB
}

variable "agent_instance_type" {
  description = "vLLM CPU inference node"
  type        = string
  default     = "m7a.2xlarge" # 8 vCPU (8 physical cores) / 32 GiB
}

variable "agent_count" {
  type    = number
  default = 1
}

variable "gpu_instance_type" {
  description = "g6.xlarge = 1x NVIDIA L4 24 GB, same GPU as the GCP G2 plan"
  type        = string
  default     = "g6.xlarge"
}

variable "gpu_agent_count" {
  description = "Needs a Spot/On-Demand 'G and VT' vCPU quota >= 4 in the region (new accounts start at 0)"
  type        = number
  default     = 0
}

variable "use_spot" {
  description = "Run agents (inference nodes) on Spot"
  type        = bool
  default     = true
}

variable "server_use_spot" {
  description = "Also run the k3s server on Spot (cheaper, but an interruption takes the control plane down)"
  type        = bool
  default     = false
}

variable "allow_nodeports_from_ingress" {
  description = "Open NodePorts to ingress_security_group_id (a plain bool: count cannot depend on an id known only after apply)"
  type        = bool
  default     = false
}

variable "ingress_security_group_id" {
  description = "Security group of the NGINX tier allowed to reach NodePorts (null = none)"
  type        = string
  default     = null
}

variable "backup_bucket_arn" {
  type = string
}
