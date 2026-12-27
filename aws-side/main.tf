terraform{
    required_providers{
        aws = {
            source  = "hashicorp/aws"
            version = "~> 5.0"
        }
    }
}

provider "aws" {
  region = var.aws_region
}

# Creates the VPC for the source EC2 instance.
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
 
  tags = {
    Name    = "vpc-migrate-${var.yourname}"
    project = "azure-migrate-lab"
  }
}
 
# Connects the VPC to the internet.
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
 
  tags = {
    Name = "igw-migrate-${var.yourname}"
  }
}
 
# Places the source EC2 instance in a public subnet.
resource "aws_subnet" "main" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "${var.aws_region}a"
  map_public_ip_on_launch = true
 
  tags = {
    Name = "snet-migrate-${var.yourname}"
  }
}
 
# Routes outbound subnet traffic through the internet gateway.
resource "aws_route_table" "main" {
  vpc_id = aws_vpc.main.id
 
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
 
  tags = {
    Name = "rt-migrate-${var.yourname}"
  }
}
 
# Associates the public route table with the subnet.
resource "aws_route_table_association" "main" {
  subnet_id      = aws_subnet.main.id
  route_table_id = aws_route_table.main.id
}


# Allows HTTPS and RDP ingress and outbound traffic for the source VM.
resource "aws_security_group" "source_vm" {
  name        = "sgmigrate-source-${var.yourname}"
  description = "Allow HTTPS and RDP for Azure Migrate lab"
  vpc_id      = aws_vpc.main.id
 
  ingress {
    description = "HTTPS for Azure Migrate appliance communication"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
 
  ingress {
    description = "RDP for admin access"
    from_port   = 3389
    to_port     = 3389
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
 
  egress {
    description = "Allow all outbound"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

   ingress {
    description = "WinRM HTTP for Azure Migrate discovery appliance" ## not in the lab: discovery connects over WinRM 5985
    from_port   = 5985
    to_port     = 5985
    protocol    = "tcp"
    cidr_blocks = ["20.120.100.21/32", "20.115.30.140/32"] ## appliance public IPs only: discovery appliance, plus the replication appliance, which also discovers the server over WinRM before replication
  }

  ## not in the lab: the replication appliance push-installs the Mobility agent over SMB and WMI/RPC.
  ## Allowed from the replication appliance's public IP only. Remove these rules once the agent is installed.
  ingress {
    description = "SMB for Mobility agent push install"
    from_port   = 445
    to_port     = 445
    protocol    = "tcp"
    cidr_blocks = ["20.115.30.140/32"]
  }

  ingress {
    description = "RPC endpoint mapper (WMI) for Mobility agent push install"
    from_port   = 135
    to_port     = 135
    protocol    = "tcp"
    cidr_blocks = ["20.115.30.140/32"]
  }

  ingress {
    description = "RPC dynamic ports (WMI) for Mobility agent push install"
    from_port   = 49152
    to_port     = 65535
    protocol    = "tcp"
    cidr_blocks = ["20.115.30.140/32"]
  }
 
  tags = {
    Name = "sgmigrate-source-${var.yourname}"
  }
}

# Defines the EC2 service as the trusted principal for the migration role.
data "aws_iam_policy_document" "assume_role" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
    actions = ["sts:AssumeRole"]
  }
}
 
# Defines the EC2 permissions granted to the migration role and user.
data "aws_iam_policy_document" "migrate_permissions" {
  statement {
    effect = "Allow"
    actions = [
      "ec2:DescribeInstances",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeVolumes",
      "ec2:DescribeSnapshots",
      "ec2:DescribeImages",
      "ec2:DescribeRegions",
      "ec2:CreateSnapshot",
      "ec2:DeleteSnapshot",
      "ec2:DescribeTags"
    ]
    resources = ["*"]
  }
}
 
# Creates the IAM role that EC2 assumes for migration permissions.
resource "aws_iam_role" "migrate_role" {
  name               = "role-azure-migrate-${var.yourname}"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
 
  tags = {
    project = "azure-migrate-lab"
  }
}
 
# Creates the IAM policy from the migration permissions document.
resource "aws_iam_policy" "migrate_policy" {
  name   = "policy-azure-migrate-${var.yourname}"
  policy = data.aws_iam_policy_document.migrate_permissions.json
}
 
# Attaches the migration policy to the EC2 IAM role.
resource "aws_iam_role_policy_attachment" "migrate_attach" {
  role       = aws_iam_role.migrate_role.name
  policy_arn = aws_iam_policy.migrate_policy.arn
}
 
# Makes the migration role available to the EC2 instance.
resource "aws_iam_instance_profile" "migrate_profile" {
  name = "profile-azure-migrate-${var.yourname}"
  role = aws_iam_role.migrate_role.name
}

# Launches the Windows source VM to be migrated to Azure.
resource "aws_instance" "source_vm" {
  ami                    = var.windows_ami
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.main.id
  vpc_security_group_ids = [aws_security_group.source_vm.id]
  iam_instance_profile   = aws_iam_instance_profile.migrate_profile.name
 
  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = false
  }
 
  user_data = <<-EOF
    <powershell>
    net user Administrator "${var.admin_password}"
    </powershell>
  EOF
 
  volume_tags = {
    Name    = "vol-migrate-source-${var.yourname}"
    project = "azure-migrate-lab"
  }
 
  tags = {
    Name    = "ec2-migrate-source-${var.yourname}"
    project = "azure-migrate-lab"
  }
}

# Creates the IAM user for Azure Migrate access.
resource "aws_iam_user" "migrate_user" {
  name = "svc-azure-migrate-${var.yourname}"
 
  tags = {
    project = "azure-migrate-lab"
  }
}
 
# Grants the IAM user the migration policy permissions.
resource "aws_iam_user_policy_attachment" "migrate_user_policy" {
  user       = aws_iam_user.migrate_user.name
  policy_arn = aws_iam_policy.migrate_policy.arn
}
 
# Creates programmatic credentials for the migration IAM user.
resource "aws_iam_access_key" "migrate_user_key" {
  user = aws_iam_user.migrate_user.name
}
