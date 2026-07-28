variable "aws_region" {
  description = "AWS region - sa-east-1 (São Paulo) is closest to Linode's br-gru, lowest latency"
  type        = string
  default     = "sa-east-1"
}

variable "vpc_cidr" {
  description = "AWS-side VPC CIDR. Must not overlap the Linode VPC CIDR (see linode/variables.tf vpc_subnet_cidr)."
  type        = string
  default     = "10.0.0.0/16"
}

variable "subnet_cidr" {
  description = "Subnet CIDR for the test EC2 instance, carved out of vpc_cidr"
  type        = string
  default     = "10.0.1.0/24"
}

variable "linode_vpc_cidr" {
  description = "The Linode-side VPC CIDR (see linode/variables.tf vpc_subnet_cidr) - the AWS route table sends traffic for this range through the VPN"
  type        = string
  default     = "10.4.0.0/14"
}

variable "linode_vpn_gateway_public_ip" {
  description = "Public IP of the strongSwan VPN gateway on the Linode side - the AWS Customer Gateway peers with this. Get it with: terraform output -raw vpn_gateway_public_ip (run from linode/)"
  type        = string
}

variable "customer_gateway_bgp_asn" {
  description = "BGP ASN for the Customer Gateway resource. Required by the AWS API even though this test uses static routing, not BGP."
  type        = number
  default     = 65000
}

variable "admin_cidr" {
  description = "Your IPv4/32 CIDR - allowed to SSH into the test EC2 instance"
  type        = string
}

variable "ssh_public_key" {
  description = "SSH public key content for the test EC2 instance's key pair"
  type        = string
}
