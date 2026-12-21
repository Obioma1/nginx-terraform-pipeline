# Copy these three values into GitHub → Settings → Secrets and variables →
# Actions → Variables.

output "TF_STATE_BUCKET" {
  value = aws_s3_bucket.tfstate.bucket
}

output "AWS_ROLE_ARN" {
  value = aws_iam_role.github_actions.arn
}

output "AWS_REGION" {
  value = var.aws_region
}
