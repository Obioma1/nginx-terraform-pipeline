# =============================================================================
# Terraform settings, provider and remote backend.
# =============================================================================

terraform {
  # 1.10+ is needed for S3-native state locking (use_lockfile below).
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0" # any 6.x, never 7.0 (major versions can break things)
    }
  }

  # Remote backend: state lives in S3, not on a laptop, so the pipeline and
  # every engineer share ONE source of truth.
  #
  # bucket and region are NOT written here: backend blocks cannot use
  # variables, so the pipeline passes them with -backend-config at init time.
  backend "s3" {
    key          = "nginx-demo/terraform.tfstate" # path of the state file inside the bucket
    encrypt      = true                           # encrypt the state at rest
    use_lockfile = true                           # S3 lock file stops two applies running at once
  }
}

provider "aws" {
  region = var.aws_region

  # Every resource gets these tags automatically — useful for cost reports.
  default_tags {
    tags = {
      Project   = var.project_name
      ManagedBy = "Terraform"
    }
  }
}
