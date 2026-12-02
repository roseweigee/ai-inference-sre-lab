variable "bucket_name" {
  type = string
}

variable "retention_days" {
  type    = number
  default = 180
}

variable "force_destroy" {
  description = "true only in dev, so `terraform destroy` can remove a non-empty bucket"
  type        = bool
  default     = false
}
