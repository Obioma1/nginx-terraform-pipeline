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
