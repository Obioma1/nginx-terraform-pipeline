# Build it step by step

This guide builds the whole project from an **empty folder**. Every command comes with three things:

- **What it does**
- **Why it matters** (the part interviewers ask about)
- **What you should see**, so you know it worked

You'll build the infrastructure **layer by layer from your laptop** first, checking each layer in AWS, so you understand every piece. Then you'll hand it over to a **GitHub Actions pipeline**, which owns all changes from then on.

| Part | What you build | Time |
|---|---|---|
| 0 | Tools and AWS login | 15 min |
| 1 | Project skeleton and Git | 5 min |
| 2 | Bootstrap: state bucket and GitHub login role | 15 min |
| 3 | Connect the main project to remote state | 10 min |
| 4 | Network → firewall → IAM → server, one layer at a time | 30 min |
| 5 | Push to GitHub, set variables and the approval gate | 10 min |
| 6 | The CI/CD pipeline | 15 min |
| 7 | The pull request loop | 10 min |
| 8 | Break it and fix it (interview practice) | 15 min |
| 9 | Tear it all down | 5 min |

> **Cost:** a t3.micro instance and a small disk cost a few dollars a month. Do Part 9 when you finish.
>
> **Windows users:** run the commands in **Git Bash** or **WSL**. They're written for a bash shell.

---

## Part 0: Tools and AWS login

### 0.1 Check your tools

```bash
aws --version
terraform -version
git --version
gh --version
session-manager-plugin --version
```

**What it does:** prints the version of each tool.

**Why it matters:**
- **Terraform must be 1.10 or newer.** This project uses S3-native state locking (`use_lockfile`), which older versions don't have.
- **`gh` (the GitHub CLI)** lets you create the repo, set variables and watch pipeline runs from the terminal.
- **The Session Manager plugin** lets `aws ssm start-session` open a shell on your server with no SSH key.

**What you should see:** a version number for each tool. Install anything missing:
- [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
- [Terraform](https://developer.hashicorp.com/terraform/install)
- [GitHub CLI](https://cli.github.com/)
- [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)

### 0.2 Log in to AWS

```bash
aws configure sso      # recommended if your account uses IAM Identity Center
# or
aws configure          # access key for an IAM admin user (never the root user)
```

**What it does:** saves credentials the AWS CLI and Terraform will use.

**Why it matters:** Terraform has no login of its own. It uses whatever AWS credentials your shell has. **Never use the root user**, because its credentials can't be limited.

### 0.3 Confirm who you are

```bash
aws sts get-caller-identity
```

**What it does:** asks AWS which account and identity your credentials belong to.

**Why it matters:** this is the single most useful sanity check in AWS. Deploying to the **wrong account** is a classic and expensive mistake. Run it whenever you're unsure.

**What you should see:**
```json
{
    "UserId": "AIDA...",
    "Account": "123456789012",
    "Arn": "arn:aws:iam::123456789012:user/your-name"
}
```

### 0.4 Set two shell variables

```bash
export AWS_REGION="eu-west-2"
export GITHUB_REPO="your-github-username/nginx-terraform-pipeline"
```

**What it does:** stores values that later commands reuse.

**Why it matters:**
- **`AWS_REGION`:** the AWS CLI reads it automatically, so every check you run looks in **London (eu-west-2)**, where Terraform builds things. Otherwise your CLI might look in a different region and show "nothing there".
- **`GITHUB_REPO`:** pick your repo name **now**. The bootstrap writes it into the AWS trust policy, so the name must match the GitHub repo you create in Part 5 exactly.

> These variables only last for the current terminal. If you open a new one, run them again.

### 0.5 Log in to GitHub

```bash
gh auth login
```

**What it does:** connects the GitHub CLI to your account (pick GitHub.com, then HTTPS, then browser login).

---

## Part 1: Project skeleton

### 1.1 Create the folder and the Git repository

```bash
mkdir nginx-terraform-pipeline
cd nginx-terraform-pipeline
git init -b main
mkdir -p bootstrap terraform .github/workflows
```

**What it does:**
- **`git init -b main`** turns the folder into a Git repository with `main` as the default branch.
- **`mkdir -p`** creates all three folders at once. `-p` also creates parent folders and doesn't complain if they already exist.

**Why it matters:**
- **The branch must be called `main`.** The AWS trust policy and the pipeline both expect it.
- **The layout separates three concerns:** one-time setup (`bootstrap/`), the real infrastructure (`terraform/`) and automation (`.github/workflows/`).

### 1.2 Create `.gitignore` first, before anything else

Create this file in the project root:

**`.gitignore`**

````gitignore
# Terraform working directory (providers, modules) — recreated by `terraform init`
.terraform/

# State files can contain secrets — never commit them
*.tfstate
*.tfstate.*

# Saved plans and crash logs
tfplan
*.tfplan
crash.log
crash.*.log

# Local backend settings (bucket name contains your AWS account ID)
backend.hcl

# Personal variable values (keep the .example file)
*.tfvars
!*.tfvars.example

# NOTE: .terraform.lock.hcl is NOT ignored — commit it so every run uses the
# exact same provider versions.
````

```bash
git add .gitignore
git commit -m "Add .gitignore"
```

**Why it matters:** **state files can contain secrets in plain text.** Adding `.gitignore` *before* any state exists means you can't accidentally commit one. Removing a secret from Git history later is painful.

Note that `.terraform.lock.hcl` is deliberately **not** ignored. You'll commit it, so every machine and pipeline run uses identical provider versions.

### 1.3 Create `.gitattributes` (essential on Windows)

Create this file in the project root too:

**`.gitattributes`**

````
# Always use LF line endings in this repo, on every OS.
# user_data.sh runs on Linux, and CRLF would break it.
* text=auto eol=lf
````

```bash
git add .gitattributes
git commit -m "Enforce LF line endings with .gitattributes"
git ls-files --eol
```

**What it does:** forces **LF** (Linux) line endings for every text file, on every computer. `git ls-files --eol` shows each file's endings: you want `i/lf` (in the repo) and `w/lf` (in your folder).

**Why it matters:** Git for Windows normally converts files to Windows **CRLF** endings in your folder. That breaks `user_data.sh` on Linux (`$'\r': command not found`). It also makes Terraform see a changed script on your laptop but not in the pipeline, so one of them would try to **replace your server**. If you see *"LF will be replaced by CRLF"* warnings from Git, this file is the fix.

---

## Part 2: Bootstrap (state bucket and GitHub login role)

**The problem this solves:** the pipeline will keep Terraform's state in an S3 bucket. But something has to create that bucket first, and it can't store its own state in a bucket that doesn't exist yet. So this small config runs **once, from your laptop, with local state**.

It also creates the **OIDC trust** that lets GitHub Actions log in to AWS without stored access keys.

### 2.1 Write the files

Create these three files in `bootstrap/`.

**`bootstrap/variables.tf`**

````hcl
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
````

**What to notice:** the `validation` block rejects a badly formed repo name *before* anything gets built.

**`bootstrap/main.tf`**

````hcl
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
````

**What to notice:**
- **Four bucket protections:** versioning (roll back a bad state), encryption, blocked public access, and `prevent_destroy`.
- **The trust policy's `sub` condition** is what stops *other people's* repos from assuming your role. Leaving it out is a real, common security hole.
- **The deploy permissions are scoped:** IAM actions only on resources named `nginx-demo-*`. It is not admin.

**`bootstrap/outputs.tf`**

````hcl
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
````

### 2.2 `terraform init`

```bash
cd bootstrap
terraform init
```

**What it does:** prepares the folder:
- downloads the AWS provider plugin into a hidden `.terraform/` folder
- writes `.terraform.lock.hcl`, recording the exact provider version and checksums
- sets up the backend (local here, so state goes to `terraform.tfstate` in this folder)

**Why it matters:** it's always the **first command** in any Terraform folder. Re-run it whenever you add a provider, change a version or change the backend.

**What you should see:** `Terraform has been successfully initialized!`

### 2.3 `terraform fmt` and `terraform validate`

```bash
terraform fmt
terraform validate
```

**What it does:**
- **`fmt`** rewrites files into Terraform's standard layout: indentation, aligned `=` signs.
- **`validate`** checks syntax and references (e.g. that `aws_s3_bucket.tfstate` actually exists) **without contacting AWS**.

**Why it matters:**
- **`fmt`** keeps everyone's code identical in style, so pull request diffs show real changes, not whitespace. The pipeline runs `fmt -check` and **fails** on unformatted code.
- **`validate`** catches typos in seconds, before you spend time on a plan.

**What you should see:** `fmt` lists any files it changed (or nothing). `validate` prints `Success! The configuration is valid.`

### 2.4 `terraform plan`

```bash
terraform plan -var="github_repo=$GITHUB_REPO" -out=bootstrap.tfplan
```

**What it does:** compares your code with what really exists in AWS (and in state), then shows exactly what it *would* do. It changes nothing.
- **`-var`** passes a variable value on the command line.
- **`-out`** saves the plan to a file.

**Why it matters:** the plan is your safety net. **Always read it before applying.** The symbols:

| Symbol | Meaning |
|---|---|
| `+` | create |
| `~` | update in place |
| `-` | destroy |
| `-/+` | destroy and recreate (replacement — watch for downtime) |

**What you should see:** `Plan: 7 to add, 0 to change, 0 to destroy.` (6 if you set `create_oidc_provider=false`).

### 2.5 `terraform apply`

```bash
terraform apply bootstrap.tfplan
```

**What it does:** carries out the saved plan.

**Why it matters:** applying a **saved plan** means AWS gets exactly what you reviewed, even if something changed in between. That's why it doesn't ask "yes?": you approved it when you read the plan. The pipeline works the same way.

**What you should see:** `Apply complete! Resources: 7 added, 0 changed, 0 destroyed.` and three outputs.

> **Error "Provider with url https://token.actions.githubusercontent.com already exists"?** Your account already has a GitHub OIDC provider (only one is allowed per account). Re-run the plan with `-var="create_oidc_provider=false"` added, then apply.

### 2.6 `terraform output`

```bash
terraform output
```

**What it does:** prints the outputs stored in state, at any time, without re-applying.

**What you should see:**
```
AWS_REGION      = "eu-west-2"
AWS_ROLE_ARN    = "arn:aws:iam::123456789012:role/nginx-demo-github-actions"
TF_STATE_BUCKET = "nginx-demo-tfstate-123456789012"
```

### 2.7 Check it in AWS

```bash
aws s3api get-bucket-versioning --bucket "$(terraform output -raw TF_STATE_BUCKET)"
aws iam get-role --role-name nginx-demo-github-actions \
  --query 'Role.AssumeRolePolicyDocument.Statement[0].Condition'
```

**What it does:**
- the first command confirms the bucket has versioning on
- the second prints the trust policy conditions
- **`-raw`** prints the output without quotes, so it can be used inside `$( … )`

**Why it matters:** "trust but verify". In an interview, *"and I confirmed it with the CLI"* is a strong answer.

**What you should see:** `"Status": "Enabled"`, and the `aud` and `sub` conditions with your repo name in them.

### 2.8 Commit

```bash
cd ..
git add bootstrap
git status
git commit -m "Add bootstrap: state bucket and GitHub OIDC role"
```

**Why `git status` matters:** check what's staged before committing. You should see the three `.tf` files and `.terraform.lock.hcl`, but **not** `terraform.tfstate` or `bootstrap.tfplan`. That's `.gitignore` doing its job.

> **Keep `bootstrap/terraform.tfstate` safe** (back it up somewhere private). It's the only record of the bootstrap resources.

---

## Part 3: Connect the main project to remote state

### 3.1 Write the settings and inputs

Create these in `terraform/`.

**`terraform/versions.tf`**

````hcl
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
````

**What to notice:** the `backend "s3"` block has **no bucket name**. Backend blocks can't use variables, so the bucket is supplied when you run `init`.

**`terraform/variables.tf`**

````hcl
# =============================================================================
# Inputs. Defaults let the pipeline run with no .tfvars file at all.
# =============================================================================

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-west-2" # London
}

variable "project_name" {
  description = "Prefix used in every resource name"
  type        = string
  default     = "nginx-demo"
}

variable "vpc_cidr" {
  description = "IP range for the whole VPC (65,536 addresses)"
  type        = string
  default     = "10.0.0.0/16"
}

variable "public_subnet_cidr" {
  description = "IP range for the public subnet (256 addresses, 251 usable — AWS reserves 5)"
  type        = string
  default     = "10.0.1.0/24"
}

variable "instance_type" {
  description = "EC2 size. t3.micro is small and cheap."
  type        = string
  default     = "t3.micro"
}

# SSH is OFF by default: we connect with SSM Session Manager instead (no open
# port 22, no keys to lose). Set both of these only if you want to practise SSH.
variable "ssh_allowed_cidr" {
  description = "Your IP in CIDR form, e.g. 203.0.113.10/32, to allow SSH. null = no SSH rule."
  type        = string
  default     = null
}

variable "key_name" {
  description = "Name of an existing EC2 key pair for SSH. null = no key."
  type        = string
  default     = null
}
````

**What to notice:** every variable has a default, so the pipeline needs no `.tfvars` file. SSH is off unless you opt in.

**`terraform/terraform.tfvars.example`**

````hcl
# Optional. Copy to terraform.tfvars to override defaults when running locally.
# (*.tfvars is git-ignored, so personal values like your IP never get committed.)

aws_region    = "eu-west-2"
project_name  = "nginx-demo"
instance_type = "t3.micro"

# Uncomment to practise SSH (find your IP with: curl -s https://checkip.amazonaws.com)
# ssh_allowed_cidr = "203.0.113.10/32"
# key_name         = "my-keypair"
````


### 3.2 Create a local backend config file

```bash
cd terraform
cat > backend.hcl <<EOF
bucket = "$(terraform -chdir=../bootstrap output -raw TF_STATE_BUCKET)"
region = "eu-west-2"
EOF
cat backend.hcl
```

**What it does:**
- **`terraform -chdir=../bootstrap output -raw …`** reads the bucket name from the bootstrap's state without leaving this folder.
- **`cat > file <<EOF … EOF`** writes the lines in between into `backend.hcl`.

**Why it matters:** your laptop needs the bucket name; the pipeline gets it from a GitHub variable instead. `backend.hcl` is git-ignored because the name contains your AWS account ID.

### 3.3 `terraform init` with a remote backend

```bash
terraform init -backend-config=backend.hcl
```

**What it does:** downloads the AWS provider and connects this folder to the S3 bucket. From now on, state lives at `s3://<bucket>/nginx-demo/terraform.tfstate`.

**Why it matters:** **remote state is what lets a team (and a pipeline) share one source of truth.** If state lived on your laptop, the pipeline would think nothing exists and try to create everything again.

**What you should see:** `Successfully configured the backend "s3"!`

### 3.4 Lock providers for every platform

```bash
terraform providers lock \
  -platform=linux_amd64 \
  -platform=darwin_amd64 \
  -platform=darwin_arm64 \
  -platform=windows_amd64
```

**What it does:** records provider checksums in `.terraform.lock.hcl` for Linux, Mac (Intel and Apple Silicon) and Windows.

**Why it matters:** by default the lock file only has checksums for *your* computer. **GitHub's runners are Linux.** Locking all platforms prevents "checksum mismatch" errors in the pipeline.

### 3.5 First plan

```bash
terraform plan
```

**What you should see:** `No changes. Your infrastructure matches the configuration.`

**Why it matters:** there are no resources yet, so "no changes" is correct. It proves that your credentials work, the bucket is reachable, and locking works.

---

## Part 4: Build the infrastructure, one layer at a time

Building in layers means a mistake is easy to find: only the newest file can have caused it.

### 4a. Network

**`terraform/network.tf`**

````hcl
# =============================================================================
# Networking: VPC → Internet Gateway → public subnet → route table.
# Without ALL four, an instance cannot be reached from the internet.
# =============================================================================

# Look up the Availability Zones in the region so nothing is hard-coded.
data "aws_availability_zones" "available" {
  state = "available"
}

# The VPC: your own private, isolated network in AWS.
resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true # instances can resolve DNS names
  enable_dns_hostnames = true # instances get public DNS names like ec2-x-x-x-x...

  tags = {
    Name = "${var.project_name}-vpc"
  }
}

# Internet Gateway: the VPC's door to the internet.
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id # this reference also tells Terraform: create the VPC first

  tags = {
    Name = "${var.project_name}-igw"
  }
}

# Public subnet in the first AZ.
resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = var.public_subnet_cidr
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true # instances launched here get a public IP

  tags = {
    Name = "${var.project_name}-public-subnet"
  }
}

# Route table: "traffic for anywhere (0.0.0.0/0) goes out via the IGW".
# THIS route is what makes a subnet "public". A private subnet has no route
# to an IGW (it would use a NAT gateway for outbound-only access).
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = {
    Name = "${var.project_name}-public-rt"
  }
}

# Attach the route table to the subnet.
resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}
````

```bash
terraform fmt
terraform validate
terraform plan
```

**What you should see:** `Plan: 5 to add` (VPC, internet gateway, subnet, route table, association).

```bash
terraform apply
```

**What it does:** with no saved plan, `apply` makes a fresh plan, shows it, and waits.

**Why it matters:** this is the interactive approval. **Read the plan, then type `yes`.** Anything else cancels.

**Check it:**

```bash
terraform state list
```

**What it does:** lists every resource Terraform is tracking in state.

**Why it matters:** if it's not in state, Terraform doesn't manage it. This is how you see what Terraform "knows".

```bash
aws ec2 describe-route-tables \
  --filters Name=tag:Name,Values=nginx-demo-public-rt \
  --query 'RouteTables[].Routes[]' --output table
```

**What it does:** shows the public route table's routes.
- **`--filters`** narrows the results by tag.
- **`--query`** picks fields out of the response (JMESPath).
- **`--output table`** makes it readable.

**What you should see:** a route with destination `0.0.0.0/0` going to `igw-…`.

**Why it matters:** **that route is what makes the subnet public.** A subnet is not public because of its name. Interviewers love asking this.

### 4b. Firewall (security group)

**`terraform/security.tf`**

````hcl
# =============================================================================
# Security group: a stateful, instance-level firewall.
# Stateful = if a request is allowed IN, its reply is automatically allowed OUT.
# (A NACL is the stateless, subnet-level equivalent.)
# =============================================================================

resource "aws_security_group" "web" {
  name        = "${var.project_name}-web-sg"
  description = "Allow HTTP in, all traffic out"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = "${var.project_name}-web-sg"
  }
}

# Inbound HTTP (port 80) from anywhere — it's a public website.
resource "aws_vpc_security_group_ingress_rule" "http" {
  security_group_id = aws_security_group.web.id
  description       = "HTTP from the internet"
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
}

# Inbound SSH (port 22) ONLY if you set ssh_allowed_cidr, and only from that IP.
# count = 0 means "don't create this resource at all".
resource "aws_vpc_security_group_ingress_rule" "ssh" {
  count = var.ssh_allowed_cidr == null ? 0 : 1

  security_group_id = aws_security_group.web.id
  description       = "SSH from my IP only"
  cidr_ipv4         = var.ssh_allowed_cidr
  from_port         = 22
  to_port           = 22
  ip_protocol       = "tcp"
}

# Outbound: allow everything, so the instance can download packages (dnf)
# and talk to the SSM service.
resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.web.id
  description       = "All outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1" # -1 = all protocols, all ports
}
````

```bash
terraform fmt && terraform validate && terraform plan
```

**What it does:** `&&` runs the next command only if the previous one succeeded. Validation fails, so no plan runs.

**What you should see:** `Plan: 3 to add` (the group, the HTTP rule and the outbound rule). The SSH rule is **not** listed, because `count = 0` while `ssh_allowed_cidr` is null.

```bash
terraform apply
```

**Check it:**

```bash
aws ec2 describe-security-groups \
  --filters Name=group-name,Values=nginx-demo-web-sg \
  --query 'SecurityGroups[].IpPermissions[].{Port:FromPort,From:IpRanges[0].CidrIp}' \
  --output table
```

**What you should see:** only port `80` from `0.0.0.0/0`. Port 22 is closed.

### 4c. IAM role for the server

**`terraform/iam.tf`**

````hcl
# =============================================================================
# IAM role for the EC2 instance, so we can log in with SSM Session Manager.
# An EC2 instance can't use a role directly — it needs an INSTANCE PROFILE,
# which is a wrapper that carries the role onto the instance.
# =============================================================================

# Trust policy: only the EC2 service may assume this role.
data "aws_iam_policy_document" "ec2_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ec2" {
  name               = "${var.project_name}-ec2-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

# AWS-managed policy that lets the SSM agent (pre-installed on Amazon Linux)
# register the instance, so `aws ssm start-session` works.
resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2" {
  name = "${var.project_name}-ec2-profile"
  role = aws_iam_role.ec2.name
}
````

```bash
terraform fmt && terraform validate && terraform plan
```

**What you should see:** `Plan: 3 to add` (role, policy attachment, instance profile).

```bash
terraform apply
```

**Check it:**

```bash
aws iam get-instance-profile --instance-profile-name nginx-demo-ec2-profile \
  --query 'InstanceProfile.Roles[].RoleName'
```

**What you should see:** `["nginx-demo-ec2-role"]`.

**Why it matters:** EC2 can only use a role through an **instance profile**. Getting this wrong is a common reason SSM or S3 access "doesn't work" on an instance.

### 4d. The server, nginx and outputs

**`terraform/user_data.sh`**

````bash
#!/bin/bash
# -----------------------------------------------------------------------------
# Runs once, as root, on the instance's first boot (via cloud-init).
# Log output: /var/log/cloud-init-output.log on the instance.
#
# NOTE: Terraform renders this with templatefile(), so ${project_name} below is
# replaced by Terraform. Bash variables are written as $VAR (no braces) so
# Terraform leaves them alone.
# -----------------------------------------------------------------------------

# -e  stop on the first error
# -u  error on unset variables
# -x  print each command (shows up in the log — great for debugging)
# -o pipefail  a pipeline fails if any command in it fails
set -euxo pipefail

# Amazon Linux 2023 uses dnf (older Amazon Linux 2 used yum; Ubuntu uses apt).
dnf update -y
dnf install -y nginx

# Ask the instance metadata service who we are (IMDSv2: get a token first).
TOKEN=$(curl -sS -X PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
INSTANCE_ID=$(curl -sS -H "X-aws-ec2-metadata-token: $TOKEN" \
  http://169.254.169.254/latest/meta-data/instance-id)
AZ=$(curl -sS -H "X-aws-ec2-metadata-token: $TOKEN" \
  http://169.254.169.254/latest/meta-data/placement/availability-zone)

# Replace the default nginx page with our own.
cat > /usr/share/nginx/html/index.html <<EOF
<!DOCTYPE html>
<html>
<head><title>${project_name}</title></head>
<body style="font-family: sans-serif; max-width: 40rem; margin: 4rem auto;">
  <h1>Deployed by Terraform + GitHub Actions</h1>
  <p>Project: <strong>${project_name}</strong></p>
  <p>Instance: <code>$INSTANCE_ID</code> in <code>$AZ</code></p>
  <p>Served by nginx on Amazon Linux 2023.</p>
</body>
</html>
EOF

# Start nginx now AND on every reboot.
systemctl enable --now nginx
````

**What to notice:** `${project_name}` is filled in by Terraform before the script is sent. Bash variables are written as `$VAR` (no braces) so Terraform leaves them alone.

**`terraform/compute.tf`**

````hcl
# =============================================================================
# The EC2 instance that runs nginx.
# =============================================================================

# Find the newest Amazon Linux 2023 AMI instead of hard-coding an AMI ID
# (AMI IDs differ per region and go out of date).
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"] # only official Amazon images — never a stranger's AMI

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_instance" "web" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.web.id]
  iam_instance_profile   = aws_iam_instance_profile.ec2.name
  key_name               = var.key_name # null = no SSH key

  # User data = a script cloud-init runs ONCE, as root, on first boot.
  # templatefile() fills in ${project_name} before the script is sent.
  user_data = templatefile("${path.module}/user_data.sh", {
    project_name = var.project_name
  })

  # User data only runs on first boot, so if the script changes we must
  # replace the instance for the change to take effect.
  user_data_replace_on_change = true

  # Require IMDSv2 (token-based metadata). Blocks a classic SSRF attack
  # that steals instance credentials via the metadata endpoint.
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    encrypted   = true # encrypt the disk at rest
  }

  tags = {
    Name = "${var.project_name}-web"
  }
}
````

**`terraform/outputs.tf`**

````hcl
# Printed after `terraform apply`, and readable with `terraform output`.

output "instance_id" {
  value = aws_instance.web.id
}

output "public_ip" {
  value = aws_instance.web.public_ip
}

output "website_url" {
  value = "http://${aws_instance.web.public_ip}"
}

output "ssm_connect_command" {
  description = "Shell into the instance with no SSH key and no port 22"
  value       = "aws ssm start-session --target ${aws_instance.web.id} --region ${var.aws_region}"
}
````

```bash
terraform fmt && terraform validate && terraform plan
```

**What you should see:** `Plan: 1 to add` (the instance). Notice Terraform first reads the `aws_ami` **data source** to find the newest Amazon Linux image. Data sources *read* information; resources *create* things.

```bash
terraform apply
```

**Check it:**

```bash
terraform output
```

```bash
URL=$(terraform output -raw website_url)
until curl -sf "$URL" > /dev/null; do echo "waiting for nginx..."; sleep 10; done
curl -s "$URL"
```

**What it does:**
- saves the URL in a variable
- **`until … do … done`** keeps retrying every 10 seconds until nginx answers. `curl -sf` is silent and fails on HTTP errors.
- then it prints the page

**Why it matters:** **"apply complete" doesn't mean "website working".** The instance boots first, then `user_data.sh` installs nginx, which takes 1–3 minutes. The pipeline's smoke test does exactly this check.

**What you should see:** HTML containing `Deployed by Terraform`. Open the URL in a browser too.

### 4e. Log in to the server (no SSH key)

```bash
aws ssm start-session --target "$(terraform output -raw instance_id)"
```

**What it does:** opens a shell on the instance through AWS Systems Manager. No port 22 and no key file.

**Why it matters:** this is the modern, audited way to reach servers, and a strong interview point. If you get `TargetNotConnected`, wait a minute: the SSM agent needs time to register after boot.

Inside the session, run:

```bash
sudo systemctl status nginx --no-pager
sudo ss -tulnp | grep ':80'
sudo tail -n 20 /var/log/cloud-init-output.log
exit
```

**What each command does:**
- **`systemctl status nginx`:** is the service running (`active (running)`) and enabled on boot?
- **`ss -tulnp | grep ':80'`:** which process is listening on port 80. It should be nginx.
- **`tail cloud-init-output.log`:** the output of `user_data.sh`. **This is the first place to look when a boot script fails.**
- **`exit`:** closes the session.

### 4f. Final checks and commit

```bash
terraform fmt -check -recursive
terraform validate
cd ..
git add terraform
git status
git commit -m "Add VPC, security group, IAM and nginx EC2 instance"
```

**What it does:** `fmt -check` reports problems without fixing them (exactly what the pipeline runs). `-recursive` includes subfolders.

**Why `git status` matters here:** confirm `backend.hcl` and any `terraform.tfvars` are **not** listed, but `.terraform.lock.hcl` **is**.

---

## Part 5: Put it on GitHub

### 5.1 Create the repository and push

```bash
gh repo create "$GITHUB_REPO" --public --source=. --remote=origin
git push -u origin main
```

**What it does:**
- **`gh repo create`** makes the repo on GitHub and adds it as the `origin` remote. `--source=.` means "this folder".
- **`git push -u origin main`** uploads your commits. `-u` remembers `origin main`, so later you just type `git push`.

**Why it matters:** the repo name **must equal `$GITHUB_REPO`**. Otherwise the AWS trust policy rejects the pipeline's login.

> `--public` makes approval gates free. For a private repo, use `--private` (environment reviewers then need a paid GitHub plan).

### 5.2 Set the pipeline's variables

```bash
gh variable set AWS_REGION      --body "eu-west-2"
gh variable set AWS_ROLE_ARN    --body "$(terraform -chdir=bootstrap output -raw AWS_ROLE_ARN)"
gh variable set TF_STATE_BUCKET --body "$(terraform -chdir=bootstrap output -raw TF_STATE_BUCKET)"
gh variable list
```

**What it does:** stores three repository variables that the workflow reads as `${{ vars.NAME }}`.

**Why they're variables, not secrets:** none of them is sensitive. A role ARN is useless without the trust policy allowing your repo. **That's the point of OIDC: there is no secret to leak.**

### 5.3 Create the approval gate

In the browser: **Settings → Environments → New environment** → name it `production` → tick **Required reviewers** → add yourself → **Save protection rules**.

**Why it matters:** this is the difference between:
- **Continuous Delivery:** a human approves production.
- **Continuous Deployment:** fully automatic.

You can explain both by pointing at this one setting.

### 5.4 Match the trust policy to GitHub's token (repo IDs)

GitHub may put your account's and repo's **numeric IDs** in the token's subject:

```
repo:Obioma1@55000760/nginx-terraform-pipeline@1506645239:ref:refs/heads/main
```

If it does, a trust policy written with **names only** won't match, and the pipeline's first step fails with *"Not authorized to perform sts:AssumeRoleWithWebIdentity"*. IDs are safer anyway: names can be reused by someone else after a repo is deleted, but IDs never are.

**Get your IDs:**

```bash
gh api "repos/$GITHUB_REPO" --jq '{owner_id: .owner.id, repo_id: .id}'
```

**Save them so every future bootstrap run uses them.** Terraform reads environment variables named `TF_VAR_<variable>` automatically:

```bash
echo 'export TF_VAR_github_owner_id="55000760"' >> ~/.bashrc      # your owner_id
echo 'export TF_VAR_github_repo_id="1506645239"' >> ~/.bashrc     # your repo_id
source ~/.bashrc
```

**Why save them:** if a later bootstrap apply ran *without* the IDs, it would quietly switch the trust policy back to names only and break the pipeline again.

**Update the trust policy:**

```bash
cd bootstrap
terraform plan -var="github_repo=$GITHUB_REPO" -out=bootstrap.tfplan
```

**What you should see:** `Plan: 0 to add, 1 to change, 0 to destroy`. The role's `assume_role_policy` changes in place, with each `sub` value gaining the `@` IDs.

```bash
terraform apply bootstrap.tfplan
cd ..
```

**How to diagnose this kind of failure:** AWS's audit log, CloudTrail, records failed logins *including the token's subject*. Compare it with the trust policy, letter for letter:

```bash
aws cloudtrail lookup-events --region eu-west-2 --lookup-attributes AttributeKey=EventName,AttributeValue=AssumeRoleWithWebIdentity --max-results 3 --query 'Events[].CloudTrailEvent' --output text | grep -o '"userName":"[^"]*"' | sort -u
```

---

## Part 6: The CI/CD pipeline

### 6.1 Write the workflows

**`.github/workflows/terraform.yml`**

````yaml
# =============================================================================
# CI/CD for the infrastructure.
#
#   Pull request → fmt check, validate, plan        (CI: "is this change safe?")
#   Push to main → plan, then APPLY after approval  (CD: continuous delivery)
#
# Auth: GitHub OIDC → short-lived AWS credentials. No AWS keys stored in GitHub.
#
# Repository variables needed (Settings → Secrets and variables → Actions → Variables):
#   AWS_REGION, AWS_ROLE_ARN, TF_STATE_BUCKET   (all printed by the bootstrap)
# =============================================================================
name: Terraform

on:
  pull_request:
    branches: [main]
    paths:
      - "terraform/**"
      - ".github/workflows/terraform.yml"
  push:
    branches: [main]
    paths:
      - "terraform/**"
      - ".github/workflows/terraform.yml"
  workflow_dispatch: # "Run workflow" button for manual runs

# Least privilege for the GITHUB_TOKEN.
permissions:
  id-token: write # needed to request the OIDC token that AWS trusts
  contents: read  # needed to check out the code

# Only one Terraform run at a time — they all share one state file.
# (The S3 lock file protects the state too; this just queues runs politely.)
concurrency:
  group: terraform-state
  cancel-in-progress: false

env:
  TF_IN_AUTOMATION: "true" # tidier output, no "run terraform apply next" hints
  TF_INPUT: "false"        # never wait for keyboard input in CI

defaults:
  run:
    working-directory: terraform

jobs:
  # ---------------------------------------------------------------------------
  plan:
    name: Validate & plan
    runs-on: ubuntu-latest

    steps:
      - name: Check out code
        uses: actions/checkout@v4

      - name: Log in to AWS (OIDC, no stored keys)
        uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ vars.AWS_ROLE_ARN }}
          aws-region: ${{ vars.AWS_REGION }}

      - name: Install Terraform
        uses: hashicorp/setup-terraform@v3
        with:
          terraform_version: "^1.10.0"
          terraform_wrapper: false

      - name: Check formatting
        run: terraform fmt -check -recursive

      - name: Init (connect to S3 backend)
        run: >
          terraform init
          -backend-config="bucket=${{ vars.TF_STATE_BUCKET }}"
          -backend-config="region=${{ vars.AWS_REGION }}"

      - name: Validate
        run: terraform validate

      - name: Plan
        run: terraform plan -out=tfplan

      - name: Show plan in the run summary
        run: |
          terraform show -no-color tfplan > plan.txt
          {
            echo "### Terraform plan"
            echo '```'
            cat plan.txt
            echo '```'
          } >> "$GITHUB_STEP_SUMMARY"

      # Hand the exact reviewed plan (and the provider lock file) to the apply
      # job, so what gets applied is exactly what was planned.
      - name: Save plan for the apply job
        if: github.ref == 'refs/heads/main' && github.event_name != 'pull_request'
        uses: actions/upload-artifact@v4
        with:
          name: tfplan
          path: |
            terraform/tfplan
            terraform/.terraform.lock.hcl
          include-hidden-files: true
          retention-days: 1

  # ---------------------------------------------------------------------------
  apply:
    name: Apply to production
    needs: plan
    if: github.ref == 'refs/heads/main' && github.event_name != 'pull_request'
    runs-on: ubuntu-latest

    # Environment with "Required reviewers" = a human approval gate before apply.
    environment: production

    steps:
      - name: Check out code
        uses: actions/checkout@v4

      - name: Log in to AWS (OIDC, no stored keys)
        uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ vars.AWS_ROLE_ARN }}
          aws-region: ${{ vars.AWS_REGION }}

      - name: Install Terraform
        uses: hashicorp/setup-terraform@v3
        with:
          terraform_version: "^1.10.0"
          terraform_wrapper: false

      - name: Download the reviewed plan
        uses: actions/download-artifact@v4
        with:
          name: tfplan
          path: terraform

      - name: Init (connect to S3 backend)
        run: >
          terraform init
          -backend-config="bucket=${{ vars.TF_STATE_BUCKET }}"
          -backend-config="region=${{ vars.AWS_REGION }}"

      - name: Apply the saved plan
        run: terraform apply tfplan

      # Don't trust "apply succeeded" — check the site actually serves our page.
      # User data takes a minute or two to install nginx, so retry for ~5 min.
      - name: Smoke test
        run: |
          URL=$(terraform output -raw website_url)
          echo "Testing $URL"
          for i in $(seq 1 30); do
            if curl -fsS --max-time 5 "$URL" | grep -q "Deployed by Terraform"; then
              echo "Site is up: $URL"
              echo "### Live at $URL" >> "$GITHUB_STEP_SUMMARY"
              exit 0
            fi
            echo "Attempt $i: not ready yet, waiting 10s..."
            sleep 10
          done
          echo "Site did not come up in time"
          exit 1
````

**The ideas to be able to explain:**
- **`permissions: id-token: write`** lets the job request a GitHub-signed token, which AWS exchanges for temporary credentials.
- **PRs only plan; `main` applies.** The `if:` conditions enforce this.
- **The plan file is handed to the apply job as an artifact**, so what was reviewed is exactly what ships.
- **`concurrency`** queues runs, because one state file means one run at a time.
- **The smoke test** proves the site works, not just that Terraform finished.

**`.github/workflows/destroy.yml`**

````yaml
# =============================================================================
# Tear everything down (to stop paying for it). Manual only, needs you to type
# "destroy", and goes through the same production approval gate.
# =============================================================================
name: Terraform destroy

on:
  workflow_dispatch:
    inputs:
      confirm:
        description: 'Type "destroy" to confirm'
        required: true

permissions:
  id-token: write
  contents: read

concurrency:
  group: terraform-state
  cancel-in-progress: false

env:
  TF_IN_AUTOMATION: "true"
  TF_INPUT: "false"

defaults:
  run:
    working-directory: terraform

jobs:
  destroy:
    if: github.event.inputs.confirm == 'destroy'
    runs-on: ubuntu-latest
    environment: production

    steps:
      - uses: actions/checkout@v4

      - uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ vars.AWS_ROLE_ARN }}
          aws-region: ${{ vars.AWS_REGION }}

      - uses: hashicorp/setup-terraform@v3
        with:
          terraform_version: "^1.10.0"
          terraform_wrapper: false

      - name: Init
        run: >
          terraform init
          -backend-config="bucket=${{ vars.TF_STATE_BUCKET }}"
          -backend-config="region=${{ vars.AWS_REGION }}"

      - name: Destroy
        run: terraform destroy -auto-approve
````

### 6.2 Push and watch the first run

```bash
git add .github
git commit -m "Add Terraform CI/CD and destroy workflows"
git push
gh run watch
```

**What it does:** `gh run watch` follows the latest run live in your terminal. (Or open the **Actions** tab.)

When the **Apply to production** job pauses, approve it: run page → **Review deployments** → tick `production` → **Approve and deploy**.

**What you should see:**
- **Plan:** `No changes.`
- **Apply:** `Resources: 0 added, 0 changed, 0 destroyed.`
- **Smoke test:** `Site is up: http://…`

**Why "no changes" is the best result here:** the pipeline read **the same S3 state** your laptop wrote, and it agrees with AWS. You've proved the state is shared.

> **From now on, the pipeline owns all changes.** Don't run `terraform apply` from your laptop (read-only `plan` is fine). One path to production means every change is reviewed, approved and logged.

---

## Part 7: The pull request loop

This is the everyday DevOps workflow, end to end.

### 7.1 Make a change on a branch

```bash
git switch -c update-homepage
```

**What it does:** creates a new branch and switches to it. You never work directly on `main`.

Edit `terraform/user_data.sh` and change the heading line to:

```html
  <h1>Deployed by Terraform + GitHub Actions (v2)</h1>
```

```bash
git commit -am "Update homepage heading"
git push -u origin update-homepage
gh pr create --fill
```

**What it does:**
- **`commit -am`** stages modified tracked files and commits them in one step.
- **`gh pr create --fill`** opens a pull request using your commit message as the title.

### 7.2 Review the plan

```bash
gh pr checks --watch
```

Open the run's summary page to read the plan.

**What you should see:** `Plan: 1 to add, 0 to change, 1 to destroy`, with the instance marked `-/+` (**replace**).

**Why it matters:**
- **Why replace?** User data only runs at first boot, and `user_data_replace_on_change = true` tells Terraform to build a new instance when the script changes.
- **Downtime and a new public IP.** Spotting this in a plan *before* merging is exactly what plan-on-PR is for.
- **The production fix** is an Auto Scaling Group behind a load balancer, which rolls instances with no downtime. That's a great interview point.

### 7.3 Merge, approve, verify

```bash
gh pr merge --squash --delete-branch
gh run watch
```

**What it does:**
- **`--squash`** combines the branch's commits into one tidy commit on `main`.
- **`--delete-branch`** cleans up the branch.

Approve the deployment when it pauses. The run summary shows the **new** URL, and the page shows "(v2)".

```bash
git switch main
git pull
```

**Why it matters:** this syncs your laptop with the merged `main` before you start the next change.

---

## Part 8: Break it and fix it (interview practice)

Being able to say *"I broke it on purpose and here's how I diagnosed it"* is far more convincing than any definition.

### 8.1 Drift: someone changes things in the console

```bash
cd terraform
aws ec2 create-tags --resources "$(terraform output -raw instance_id)" \
  --tags Key=Name,Value=changed-by-hand
terraform plan
```

**What you should see:** `~ update in-place`, with the `Name` tag changing from `"changed-by-hand"` back to `"nginx-demo-web"`.

**Why it matters:** this is **drift**: reality no longer matches the code. `plan` detects it.

**To fix it**, re-run the pipeline:

```bash
gh workflow run terraform.yml
gh run watch
```

The pipeline's apply puts the tag back. The code is the source of truth.

> **Bonus interview point:** if someone **adds** a brand-new security group rule by hand, Terraform won't notice. It only tracks the rules it created as separate resources. That's why console changes should be blocked with IAM policies, not just discouraged.

### 8.2 Debug a broken web server

```bash
aws ssm start-session --target "$(terraform output -raw instance_id)"
```

Inside the session:

```bash
sudo systemctl stop nginx      # simulate a crash
curl -I localhost              # fails: connection refused
sudo systemctl status nginx --no-pager   # shows inactive (dead)
sudo journalctl -u nginx -n 20 --no-pager   # nginx's own logs
sudo systemctl start nginx     # fix
curl -I localhost              # HTTP/1.1 200 OK
exit
```

**Why it matters:** this is the debugging order to describe in an interview:
1. Is the service running?
2. What do its logs say?
3. Is it listening on the port?
4. Can it be reached locally, then from outside?

### 8.3 Watch CI block bad code

```bash
cd ..
git switch -c bad-format
printf '\nvariable "messy"   {\ntype=string\ndefault="x"}\n' >> terraform/variables.tf
git commit -am "Badly formatted code"
git push -u origin bad-format
gh pr create --fill
gh pr checks --watch
```

**What you should see:** a red ✗ on **Check formatting**. The PR can't sneak unformatted code into `main`.

Clean up:

```bash
gh pr close --delete-branch
git switch main
git branch -D bad-format
```

---

## Part 9: Tear it all down

### 9.1 Destroy the infrastructure through the pipeline

```bash
gh workflow run destroy.yml -f confirm=destroy
gh run watch
```

**What it does:** starts the destroy workflow with its `confirm` input set to `destroy`. Approve it when it pauses.

**Why it matters:**
- **Destroying through the pipeline** keeps the same approval and audit trail as creating.
- **Terraform destroys in reverse dependency order:** instance first, VPC last.

**Check nothing is left running:**

```bash
aws ec2 describe-instances \
  --filters Name=tag:Project,Values=nginx-demo Name=instance-state-name,Values=pending,running \
  --query 'Reservations[].Instances[].InstanceId'
```

**What you should see:** `[]`

### 9.2 (Optional) Remove the bootstrap

The state bucket costs almost nothing, so you can keep it for next time. To remove it:

1. In `bootstrap/main.tf`, delete the `lifecycle { prevent_destroy = true }` block, and add `force_destroy = true` to the `aws_s3_bucket.tfstate` resource.
2. Run:

```bash
cd bootstrap
terraform apply -var="github_repo=$GITHUB_REPO"
terraform destroy -var="github_repo=$GITHUB_REPO"
```

**Why two steps:**
- **`prevent_destroy`** makes Terraform refuse to delete the bucket, which is a deliberate safety catch.
- **`force_destroy`** lets Terraform empty the bucket first. A versioned bucket holds every old copy of the state, and S3 won't delete a non-empty bucket.

---

## Command cheat sheet

| Command | What it does | Why it matters |
|---|---|---|
| `aws sts get-caller-identity` | Shows which AWS account you're using | Prevents deploying to the wrong account |
| `terraform init` | Downloads providers, connects the backend | First command in every folder |
| `terraform fmt` / `fmt -check` | Formats / checks formatting | Clean diffs; CI enforces it |
| `terraform validate` | Checks syntax offline | Catches typos in seconds |
| `terraform plan` | Previews changes, changes nothing | The safety net. Always read it |
| `terraform plan -out=f` + `apply f` | Applies exactly the reviewed plan | No surprises between review and apply |
| `terraform apply` | Makes the changes | Asks for `yes` when there's no saved plan |
| `terraform output -raw x` | Prints an output without quotes | Feeds values into other commands |
| `terraform state list` | Lists what Terraform manages | Shows what Terraform "knows" |
| `terraform destroy` | Deletes everything in state | Stops the bill |
| `terraform providers lock -platform=…` | Records checksums for each OS | Laptop and CI use identical providers |
| `aws ssm start-session --target i-…` | Shell with no SSH key or port 22 | Secure, audited server access |
| `systemctl status` / `journalctl -u` | Service state / service logs | First steps in debugging a server |
| `ss -tulnp` | Shows listening ports | Is the app actually listening? |
| `gh run watch` | Follows a pipeline run live | Fast feedback from the terminal |