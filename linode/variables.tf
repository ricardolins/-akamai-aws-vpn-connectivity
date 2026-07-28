variable "linode_token" {
  description = "Akamai Cloud (Linode) Personal Access Token. Export TF_VAR_linode_token instead of committing it here."
  type        = string
  sensitive   = true
}

variable "region" {
  description = "Akamai Cloud region. Must support LKE Enterprise + VPCs together."
  type        = string
  default     = "br-gru"
}

variable "cluster_label" {
  description = "Base label used to prefix all resources created for this test"
  type        = string
  default     = "vpn-test"
}

variable "enterprise_k8s_version" {
  description = "LKE Enterprise Kubernetes version. Check available versions with: curl -H \"Authorization: Bearer $TOKEN\" https://api.linode.com/v4beta/lke/tiers/enterprise/versions"
  type        = string
  default     = "v1.33.6+lke7"
}

variable "node_type" {
  description = "Linode instance type for LKE worker nodes - this is a connectivity test, not a workload benchmark, so a small type is enough"
  type        = string
  default     = "g6-standard-2"
}

variable "node_count" {
  description = "Number of worker nodes in the LKE pool"
  type        = number
  default     = 2
}

variable "vpc_subnet_cidr" {
  description = "IPv4 CIDR for the VPC subnet shared by the LKE cluster and the VPN gateway. LKE Enterprise requires the prefix to be exactly /13 or /14. Must not overlap the AWS-side VPC CIDR (see aws/variables.tf)."
  type        = string
  default     = "10.4.0.0/14"
}

variable "vpn_gateway_type" {
  description = "Linode instance type for the strongSwan VPN gateway"
  type        = string
  default     = "g6-standard-1"
}

variable "aws_vpc_cidr" {
  description = "The AWS-side VPC CIDR (see aws/variables.tf) - used to set up SNAT/masquerade on the VPN gateway so traffic from AWS reaching the LKE nodes appears to come from the gateway's own VPC IP. This avoids needing any routing changes on the LKE nodes themselves (which Terraform can't easily push into managed LKE node OS)."
  type        = string
  default     = "10.0.0.0/16"
}

variable "allowed_ipsec_cidrs" {
  description = "AWS VPN Connection tunnel outside IPs (as /32 CIDRs) allowed to reach IKE/NAT-T/ESP on the VPN gateway. Empty until the aws/ Terraform creates the VPN Connection - see network.tf. Never widen this to 0.0.0.0/0."
  type        = list(string)
  default     = []
}

variable "ssh_authorized_keys" {
  description = "SSH public keys allowed to log into the VPN gateway instance"
  type        = list(string)
  default     = []
}

variable "admin_ssh_cidr" {
  description = "Your IPv4/32 CIDR - allowed to SSH into the VPN gateway and reach the LKE control plane ACL"
  type        = string
}

variable "admin_ssh_cidr_v6" {
  description = "Your IPv6/128 CIDR, if you have one - the LKE Enterprise control plane ACL blocks kubectl otherwise (Go's HTTP client prefers IPv6 when available, causing a silent TLS-handshake-timeout hang instead of a clean failure)."
  type        = string
  default     = "::/128"
}
