# nginx on AWS: Terraform + GitHub Actions

A small but production-shaped project: **Terraform** builds a VPC and an EC2 instance running **nginx**, and a **GitHub Actions** pipeline plans every change on a pull request and applies it to AWS after approval when it merges to `main`.

No AWS access keys are stored anywhere: GitHub logs in to AWS with **OIDC** (short-lived credentials).

> **New to this?** [GUIDE.md](GUIDE.md) builds the whole project from an empty folder, one command at a time, explaining why each one matters.

## Architecture (high level)

```mermaid
flowchart LR
    dev["Engineer"]
    visitor["Website visitor"]

    subgraph github["GitHub"]
        repo["Repository<br/>Terraform code"]
        actions["GitHub Actions<br/>CI: plan on PR<br/>CD: approve, apply, smoke test"]
    end

    subgraph aws["AWS account (eu-west-2)"]
        role["IAM role<br/>trusted via OIDC"]
        state[("S3 bucket<br/>Terraform state")]
        subgraph vpc["VPC"]
            igw["Internet Gateway"]
            web["EC2 instance<br/>nginx web server"]
        end
    end

    dev -->|"git push / pull request"| repo
    repo -->|"triggers"| actions
    actions -->|"1. log in, short-lived credentials"| role
    actions -->|"2. read / write state"| state
    actions -->|"3. terraform apply"| web
    visitor -->|"HTTP port 80"| igw
    igw --> web
```

**How to read it:**
1. **The engineer** changes Terraform code and pushes it to GitHub.
2. **GitHub Actions** logs in to AWS with **OIDC**, so no access keys are stored. It reads the current state from **S3**, works out what needs to change, and (after a human approves) applies it.
3. **Visitors** reach the **nginx** web server on EC2 through the VPC's **internet gateway**.

**The pipeline in one line:** pull request → format check, validate, plan → merge → plan → **approval** → apply → smoke test.

## Repository layout

```
.
├── bootstrap/                  # run ONCE locally: state bucket + GitHub OIDC role
│   ├── main.tf
│   ├── variables.tf
│   └── outputs.tf
├── terraform/                  # the actual infrastructure (run by the pipeline)
│   ├── versions.tf             # Terraform/provider versions + S3 backend
│   ├── variables.tf            # inputs with sensible defaults
│   ├── network.tf              # VPC, internet gateway, subnet, route table
│   ├── security.tf             # security group rules
│   ├── iam.tf                  # EC2 role so you can log in with SSM
│   ├── compute.tf              # AMI lookup + EC2 instance
│   ├── user_data.sh            # first-boot script: installs nginx
│   ├── outputs.tf              # URL, IP, connect command
│   └── terraform.tfvars.example
├── .github/workflows/
│   ├── terraform.yml           # PR → plan; main → approve → apply → smoke test
│   └── destroy.yml             # manual teardown
├── GUIDE.md                    # build it yourself, step by step
├── .gitattributes              # forces LF line endings (Windows safety)
└── .gitignore
```

---

## Setup (about 20 minutes)

### Prerequisites
- An AWS account, and the AWS CLI configured locally with an admin user or SSO (`aws sts get-caller-identity` should work)
- Terraform 1.10 or newer installed locally
- A GitHub account and Git

### Step 1: Create the GitHub repo
Create an empty repository, e.g. `your-username/nginx-terraform-pipeline`, and push these files to it.

### Step 2: Run the bootstrap (once, from your laptop)
```bash
cd bootstrap
terraform init
terraform apply -var="github_repo=your-username/nginx-terraform-pipeline"
```
Type `yes`. It prints three outputs: `AWS_REGION`, `AWS_ROLE_ARN` and `TF_STATE_BUCKET`.

> **GitHub may put numeric IDs in its OIDC token** (e.g. `repo:owner@123/name@456:ref:refs/heads/main`). If the pipeline later fails with *"Not authorized to perform sts:AssumeRoleWithWebIdentity"*, get the IDs and re-apply with them:
> ```bash
> gh api repos/your-username/nginx-terraform-pipeline --jq '{owner_id: .owner.id, repo_id: .id}'
> export TF_VAR_github_owner_id="<owner_id>"
> export TF_VAR_github_repo_id="<repo_id>"
> terraform apply -var="github_repo=your-username/nginx-terraform-pipeline"
> ```
> IDs never change and are never reused, so they're safer than names. [GUIDE.md](GUIDE.md) step 5.4 explains how to confirm it with CloudTrail.

> If it fails with *"Provider with url https://token.actions.githubusercontent.com already exists"*, your account already has a GitHub OIDC provider. Add `-var="create_oidc_provider=false"` and run it again.

### Step 3: Add the variables to GitHub
Go to **Settings → Secrets and variables → Actions → Variables tab → New repository variable** and add all three outputs with the same names. They are *variables*, not secrets: none of them is sensitive, and that's the point of OIDC.

### Step 4: Create the approval gate
Go to **Settings → Environments → New environment**, name it `production`, tick **Required reviewers**, and add yourself.
(Required reviewers is free on public repos; private repos need a paid GitHub plan. Without it, the environment still works, just with no approval pause.)

### Step 5: Lock provider versions and push
```bash
cd terraform
terraform init -backend=false     # downloads the AWS provider, writes .terraform.lock.hcl
git add .terraform.lock.hcl
git commit -m "Lock provider versions"
git push
```

### Step 6: Watch it run
Pushing to `main` starts the **Terraform** workflow under the **Actions** tab:
1. **Validate & plan** runs, and the plan appears in the run summary.
2. **Apply to production** waits for your approval. Click **Review deployments → Approve**.
3. Apply creates everything, then the smoke test polls the site until nginx answers.
4. The URL is printed in the run summary. Open it in a browser.

### Step 7: Try the full PR flow
```bash
git checkout -b change-instance
# edit terraform/variables.tf: change instance_type default to "t3.small"
git commit -am "Bigger instance" && git push -u origin change-instance
```
Open a pull request. The pipeline runs **only the plan** and shows `~ update in-place` for the instance type. Merge it, approve, and it's applied. That's the CI/CD story in one loop.

### Step 8: Log in to the server
No SSH key needed. With the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) installed:
```bash
aws ssm start-session --target <instance_id> --region eu-west-2
sudo systemctl status nginx
sudo tail -50 /var/log/cloud-init-output.log   # see user_data.sh running
```
To practise classic SSH instead, create a key pair in the EC2 console, then set `ssh_allowed_cidr = "<your-ip>/32"` and `key_name = "<name>"`, and connect with `ssh -i key.pem ec2-user@<public_ip>`.

### Step 9: Clean up (don't skip it)
**Actions → Terraform destroy → Run workflow**, type `destroy`, and approve.
The bootstrap bucket is protected with `prevent_destroy`. To remove it too, delete that `lifecycle` block, empty the bucket, and run `terraform destroy` in `bootstrap/`.

**Cost:** a t3.micro plus a small gp3 disk costs a few dollars a month if left on. There's no NAT gateway or load balancer, which are the usual surprise costs.

---

## Walkthrough: what each part does and why

### `bootstrap/`: the chicken-and-egg problem
The pipeline keeps its state in S3, but something has to create that bucket first. The bootstrap does it from your laptop, using **local** state. It also creates:
- **The OIDC provider**, which tells AWS to trust tokens signed by GitHub Actions.
- **The IAM role**, which has two policies:
  - **The trust policy (who can assume it):** only *your* repo, and only `main`, pull requests, or the `production` environment. Without the `sub` condition, *any* GitHub repo could assume your role. That's a real, common misconfiguration. With `github_owner_id` and `github_repo_id` set, it matches your repo by its permanent IDs, not just its name.
  - **The permissions policy (what it can do):** EC2/VPC, IAM limited to resources named `nginx-demo-*`, and the state bucket. It is deliberately not `AdministratorAccess`.

### `versions.tf`
- **`required_version` / `version = "~> 6.0"`:** pins versions so a new major release can't silently break the build. `~> 6.0` means "6.anything, never 7".
- **The `backend "s3"` block** is the remote state.
  - **`use_lockfile = true`** writes a `.tflock` object in S3 so two applies can't run at once. (Older setups used a DynamoDB table for this; S3-native locking replaced it in Terraform 1.10.)
  - **Why is `bucket` missing?** Backend blocks can't use variables, so the pipeline passes it with `-backend-config` at init.
- **`default_tags`** tags every resource for cost tracking.

### `network.tf`: what makes a subnet "public"
Four resources are all required: **VPC → Internet Gateway → route table with `0.0.0.0/0 → IGW` → association with the subnet**. Forget the route and the instance is unreachable, even with a public IP. A *private* subnet is the same except it has no IGW route (it uses a NAT gateway for outbound-only access).

`aws_vpc.main.id` inside another resource is a **reference**, and it's how Terraform works out the order to create things (its dependency graph).

### `security.tf`
- **A security group is stateful:** allow port 80 in, and replies go out automatically.
- **SSH uses `count`.** `count = 0` means the rule doesn't exist, so port 22 is closed unless you opt in, and then only to your IP.
- **Egress is all-open**, so the instance can reach the package repos (`dnf`) and SSM.

### `iam.tf`
EC2 can't hold a role directly. An **instance profile** wraps the role. `AmazonSSMManagedInstanceCore` lets the pre-installed SSM agent register, so you can shell in with **no SSH keys and no open port 22**.

### `compute.tf`
- **`data "aws_ami"`** finds the newest Amazon Linux 2023 image owned by `amazon`, so no AMI ID is hard-coded (they differ per region and go stale).
- **`user_data` + `templatefile()`** pass the boot script, with `${project_name}` filled in by Terraform.
- **`user_data_replace_on_change`:** user data only runs on first boot, so a script change must replace the instance.
- **`http_tokens = "required"`** enforces IMDSv2, which blocks SSRF attacks that steal instance credentials from the metadata endpoint.
- **`encrypted = true`** encrypts the root disk at rest.

### `user_data.sh`
- **`set -euxo pipefail`** stops on errors and logs every command to `/var/log/cloud-init-output.log`.
- **`dnf install -y nginx`:** Amazon Linux 2023 uses `dnf`. Amazon Linux 2 used `yum`; Ubuntu uses `apt update && apt install`.
- **It reads the instance ID from the metadata service** using an IMDSv2 token.
- **`systemctl enable --now nginx`** starts nginx now *and* on every reboot.

### `.github/workflows/terraform.yml`
| Line / step | Why |
|---|---|
| `paths:` | Only runs when infrastructure code changes |
| `permissions: id-token: write` | Lets the job request the OIDC token AWS trusts |
| `concurrency: terraform-state` | Queues runs, because one state file means one run at a time |
| `configure-aws-credentials` + `role-to-assume` | Swaps the GitHub token for temporary AWS credentials (about 1 hour) |
| `terraform fmt -check` | Fails on unformatted code, like a linter |
| `terraform validate` | Catches syntax and reference errors without touching AWS |
| `plan -out=tfplan` + upload artifact | Saves the exact plan; apply runs **that file**, so what was reviewed is what ships |
| `.terraform.lock.hcl` in the artifact | Apply uses the identical provider build as plan |
| `if: … != 'pull_request'` | PRs only plan; only `main` applies |
| `environment: production` | Human approval gate = **Continuous Delivery**. Remove the reviewers and it becomes **Continuous Deployment** |
| Smoke test with retries | "Apply succeeded" ≠ "site works". It proves nginx is actually serving |

---

## Interview talking points this project gives you

- **CI/CD and DevOps:** "PRs run fmt, validate and plan. Merges to main apply the saved plan after a manual approval, so it's continuous delivery. A smoke test verifies the deployment."
- **IaC, Terraform vs CloudFormation:** "I used remote state in S3 with versioning, encryption and S3-native locking. CloudFormation would manage state for me inside a stack, but it's AWS-only."
- **Secrets:** "No AWS keys in GitHub. OIDC gives short-lived credentials, and the trust policy is restricted to my repo and branch."
- **Networking:** "A subnet is public because of its route to the internet gateway, not because of its name."
- **Security:** IMDSv2, encrypted disks, no port 22, a least-privilege deploy role, and a private, encrypted state bucket.
- **SSH:** "I use SSM Session Manager. If I needed SSH I'd restrict port 22 to my /32 IP and `chmod 400` the key."
- **Linux:** "user data installs nginx with dnf and enables it with systemd. I debug through `/var/log/cloud-init-output.log`."

### Questions to be ready for
1. **What's in the state file, and why not commit it to Git?** It maps code to real resource IDs and can hold secrets in plain text.
2. **What happens if someone changes the security group in the console?** That's drift. The next `plan` shows it and `apply` reverts it.
3. **Why apply a saved plan instead of running `terraform apply`?** So infrastructure can't change between review and apply.
4. **How would you make this highly available?** Private subnets in 2+ AZs, an Auto Scaling Group with a launch template, an Application Load Balancer in public subnets, HTTPS with an ACM certificate, and Route 53.
5. **How would you add staging?** Same code with separate state per environment (a different backend `key`), different `.tfvars`, and a staging job before production.

## Next steps to extend it
- HTTPS: ALB + ACM certificate + Route 53 domain
- Move the instance to a private subnet behind the ALB
- Auto Scaling Group across two AZs
- Security scanning in the PR job (`tflint`, `checkov` or `trivy config`)
- Post the plan as a PR comment
- Split the code into reusable modules (`modules/network`, `modules/web`)