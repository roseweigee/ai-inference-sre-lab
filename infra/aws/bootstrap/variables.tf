variable "region" {
  type    = string
  default = "ap-northeast-1" # Tokyo; ap-east-2 (Taipei) has fewer instance types
}

variable "project" {
  type    = string
  default = "ai-inference-sre-lab"
}

variable "owner" {
  type    = string
  default = "rhosyn-wei"
}

variable "github_repo" {
  description = "owner/name of the repository allowed to assume the plan role"
  type        = string
  default     = "roseweigee/ai-inference-sre-lab"
}
