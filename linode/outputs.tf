output "kubeconfig" {
  description = "Base64-encoded kubeconfig. Decode with: terraform output -raw kubeconfig | base64 -d > kubeconfig.yaml"
  value       = linode_lke_cluster.vpn_test.kubeconfig
  sensitive   = true
}

output "cluster_api_endpoints" {
  value = linode_lke_cluster.vpn_test.api_endpoints
}

output "vpn_gateway_public_ip" {
  description = "Public IP of the strongSwan VPN gateway - this is what the AWS Customer Gateway needs"
  value       = linode_instance.vpn_gateway.ip_address # deprecated in provider schema but still the reliable "public IPv4" field
}

output "vpn_gateway_vpc_ip" {
  description = "Private VPC IP of the VPN gateway"
  value       = local.vpn_gateway_vpc_ip
}

output "vpc_subnet_cidr" {
  value = var.vpc_subnet_cidr
}
