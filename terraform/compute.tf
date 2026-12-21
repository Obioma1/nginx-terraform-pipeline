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
