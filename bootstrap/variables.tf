variable "aws_region" {
  description = "AWS region for the state bucket. Must match AWS_REGION in GitHub."
  type        = string
  default     = "eu-west-2" # London
}

variable "project_name" {
  description = "Prefix for resource names. Must match project_name in terraform/."
  type        = string
  default     = "nginx-demo"
}

variable "github_repo" {
  description = "Your GitHub repository as owner/name, e.g. Obioma1/nginx-terraform-pipeline"
  type        = string

  validation {
    condition     = can(regex("^[^/]+/[^/]+$", var.github_repo))
    error_message = "github_repo must look like owner/name."
  }
}

variable "create_oidc_provider" {
  description = "Set to false if your AWS account already has a GitHub OIDC provider."
  type        = bool
  default     = true
}
