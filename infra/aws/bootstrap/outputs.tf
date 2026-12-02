output "state_bucket" {
  description = "Put this in envs/*/backend.hcl"
  value       = aws_s3_bucket.state.bucket
}

output "github_plan_role_arn" {
  description = "Save as the AWS_PLAN_ROLE_ARN secret in GitHub"
  value       = aws_iam_role.github_plan.arn
}
