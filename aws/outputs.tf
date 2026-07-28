output "test_instance_public_ip" {
  value = aws_instance.test.public_ip
}

output "test_instance_private_ip" {
  value = aws_instance.test.private_ip
}

output "vpn_connection_id" {
  value = aws_vpn_connection.main.id
}

output "vpc_cidr" {
  value = aws_vpc.main.cidr_block
}

output "aws_region" {
  value = var.aws_region
}

# The two tunnel outside IPs on AWS's side - feed these into
# linode/terraform.tfvars as allowed_ipsec_cidrs (as /32s) and re-apply linode/.
output "tunnel1_address" {
  value = aws_vpn_connection.main.tunnel1_address
}

output "tunnel2_address" {
  value = aws_vpn_connection.main.tunnel2_address
}

# Everything scripts/configure-tunnel.sh needs to write strongSwan's config.
output "tunnel1_preshared_key" {
  value     = aws_vpn_connection.main.tunnel1_preshared_key
  sensitive = true
}

output "tunnel2_preshared_key" {
  value     = aws_vpn_connection.main.tunnel2_preshared_key
  sensitive = true
}

output "tunnel1_cgw_inside_address" {
  value = aws_vpn_connection.main.tunnel1_cgw_inside_address
}

output "tunnel1_vgw_inside_address" {
  value = aws_vpn_connection.main.tunnel1_vgw_inside_address
}
