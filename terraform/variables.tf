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

variable "messy"   {
type=string
default="x"}
