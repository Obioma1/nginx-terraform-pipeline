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
