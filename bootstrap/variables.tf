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
  description = "Your GitHub repository as owner/name, e.g. chisom-anidebe/nginx-terraform-pipeline"
  type        = string

  validation {
    condition     = can(regex("^[^/]+/[^/]+$", var.github_repo))
    error_message = "github_repo must look like owner/name."
  }
}

# GitHub may put immutable numeric IDs in the OIDC token's subject, e.g.
#   repo:Obioma1@55000760/nginx-terraform-pipeline@1506645239:ref:refs/heads/main
# If it does (check CloudTrail, see GUIDE.md 5.4), set both IDs. IDs never
# change and are never reused, so they're safer than names.
# Find them with: gh api repos/OWNER/REPO --jq '{owner_id: .owner.id, repo_id: .id}'
variable "github_owner_id" {
  description = "Numeric ID of the repo owner, or null to match by name only"
  type        = string
  default     = null

  validation {
    condition     = var.github_owner_id == null || can(regex("^[0-9]+$", var.github_owner_id))
    error_message = "github_owner_id must be digits only, e.g. 55000760."
  }
}

variable "github_repo_id" {
  description = "Numeric ID of the repo, or null to match by name only"
  type        = string
  default     = null

  validation {
    condition     = var.github_repo_id == null || can(regex("^[0-9]+$", var.github_repo_id))
    error_message = "github_repo_id must be digits only, e.g. 1506645239."
  }
}

variable "create_oidc_provider" {
  description = "Set to false if your AWS account already has a GitHub OIDC provider."
  type        = bool
  default     = true
}