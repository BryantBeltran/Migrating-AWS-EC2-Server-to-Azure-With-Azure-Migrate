variable "aws_region" {
  description = "AWS region to deploy the source EC2 instance into."
  type        = string
  default     = "us-east-2" ## changed from the lab's us-east-1: this account's AWS Organization SCP blocks EC2 in every region except us-east-2
}
 
variable "yourname" {
  description = "Your name, lowercase, no spaces. Used to make resource names unique."
  type        = string
}
 
variable "windows_ami" {
  description = "Windows Server 2022 Base AMI ID for us-east-2. Update if using a different region."
  type        = string
  default     = "ami-09092535a4092d0ec" ## Windows Server 2022 Base in us-east-2; AMI IDs are per region, so the lab's us-east-1 AMI won't work here
}
 
variable "instance_type" {
  description = "EC2 instance type. t3.medium is the minimum for Windows Server."
  type        = string
  default     = "t3.medium"
}
 
variable "admin_password" {
  description = "Administrator password for the Windows Server instance."
  type        = string
  sensitive   = true
}
