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
  <h1>Deployed by Terraform + GitHub Actions (v2)</h1>
  <p>Project: <strong>${project_name}</strong></p>
  <p>Instance: <code>$INSTANCE_ID</code> in <code>$AZ</code></p>
  <p>Served by nginx on Amazon Linux 2023.</p>
</body>
</html>
EOF

# Start nginx now AND on every reboot.
systemctl enable --now nginx
