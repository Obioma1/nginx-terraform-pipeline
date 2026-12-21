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
