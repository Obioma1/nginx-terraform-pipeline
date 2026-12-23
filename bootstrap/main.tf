# =============================================================================
# BOOTSTRAP — run ONCE, locally, by a human with admin credentials.
#
# It creates the two things the pipeline needs before it can run:
#   1. An S3 bucket to hold the main project's Terraform state (remote backend).
#   2. A GitHub OIDC identity provider + IAM role, so GitHub Actions can log in
#      to AWS with short-lived credentials (no access keys stored anywhere).
#
# Chicken-and-egg: this config can't store its own state in the bucket it is
# creating, so it deliberately uses LOCAL state. Keep bootstrap/terraform.tfstate
# safe (don't commit it — .gitignore already excludes it).
# =============================================================================

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = var.project_name
      ManagedBy = "Terraform-bootstrap"
    }
  }
}

# Who am I? Gives us the AWS account ID so the bucket name is globally unique.
data "aws_caller_identity" "current" {}

locals {
  account_id  = data.aws_caller_identity.current.account_id
  bucket_name = "${var.project_name}-tfstate-${local.account_id}"
}

# -----------------------------------------------------------------------------
# 1. Remote state bucket
# -----------------------------------------------------------------------------
resource "aws_s3_bucket" "tfstate" {
  bucket = local.bucket_name

  # Protects the state from an accidental `terraform destroy` of the bootstrap.
  lifecycle {
    prevent_destroy = true
  }
}

# Versioning = every state write is kept, so a corrupted state can be rolled back.
resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  versioning_configuration {
    status = "Enabled"
  }
}

# State files can contain secrets in plain text, so encrypt them at rest.
resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# The state bucket must never be public.
resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# -----------------------------------------------------------------------------
# 2. GitHub OIDC provider — lets AWS trust tokens issued by GitHub Actions.
#    An AWS account can only have ONE provider for this URL. If yours already
#    has one, set create_oidc_provider = false and the existing one is reused.
# -----------------------------------------------------------------------------
resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}

locals {
  gh_owner = split("/", var.github_repo)[0]
  gh_name  = split("/", var.github_repo)[1]

  # The start of the token's "sub" claim. With IDs set it looks like
  #   repo:Obioma1@55000760/nginx-terraform-pipeline@1506645239
  # otherwise
  #   repo:Obioma1/nginx-terraform-pipeline
  gh_subject = (var.github_owner_id != null && var.github_repo_id != null
    ? "repo:${local.gh_owner}@${var.github_owner_id}/${local.gh_name}@${var.github_repo_id}"
  : "repo:${var.github_repo}")
}

locals {
  oidc_provider_arn = var.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
}

# -----------------------------------------------------------------------------
# 3. The IAM role GitHub Actions assumes.
#    Trust policy = WHO can assume it: only workflows from YOUR repo, and only
#    from the main branch, pull requests, or the "production" environment.
# -----------------------------------------------------------------------------
data "aws_iam_policy_document" "github_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    # The token must be intended for AWS STS.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # The token's "sub" (subject) says which repo/branch/environment the job is
    # running for. A job that uses `environment: production` gets the
    # environment form, which is why it is listed separately.
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values = [
        "${local.gh_subject}:ref:refs/heads/main",
        "${local.gh_subject}:pull_request",
        "${local.gh_subject}:environment:production",
      ]
    }
  }
}

resource "aws_iam_role" "github_actions" {
  name               = "${var.project_name}-github-actions"
  assume_role_policy = data.aws_iam_policy_document.github_trust.json
}

# Permissions policy = WHAT the role can do. Scoped to this project, not admin.
data "aws_iam_policy_document" "deploy" {
  # Networking + EC2 (VPC, subnet, IGW, route table, SG, instance, AMI lookup).
  statement {
    sid       = "Ec2AndVpc"
    actions   = ["ec2:*"]
    resources = ["*"]
  }

  # The main config creates an EC2 role + instance profile. Only allow IAM
  # actions on resources whose names start with the project name.
  statement {
    sid = "ProjectIamOnly"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:UpdateRole",
      "iam:TagRole", "iam:UntagRole", "iam:UpdateAssumeRolePolicy",
      "iam:AttachRolePolicy", "iam:DetachRolePolicy",
      "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole", "iam:PassRole",
      "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile",
      "iam:GetInstanceProfile", "iam:TagInstanceProfile", "iam:UntagInstanceProfile",
      "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
    ]
    resources = [
      "arn:aws:iam::${local.account_id}:role/${var.project_name}-*",
      "arn:aws:iam::${local.account_id}:instance-profile/${var.project_name}-*",
    ]
  }

  # Read/write the state file and its lock file in the state bucket.
  statement {
    sid       = "StateBucketList"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.tfstate.arn]
  }

  statement {
    sid       = "StateObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.tfstate.arn}/*"]
  }
}

resource "aws_iam_role_policy" "deploy" {
  name   = "${var.project_name}-deploy"
  role   = aws_iam_role.github_actions.id
  policy = data.aws_iam_policy_document.deploy.json
}