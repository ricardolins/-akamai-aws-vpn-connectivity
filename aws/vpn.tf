# Classic Virtual Private Gateway + static routing (not BGP) for this first
# test - BGP would need a routing daemon (e.g. FRRouting) alongside strongSwan
# on the Linode side, which is extra complexity not needed just to validate
# that the tunnel itself works.
resource "aws_vpn_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "vpn-test-vgw" }
}

resource "aws_customer_gateway" "linode" {
  bgp_asn    = var.customer_gateway_bgp_asn
  ip_address = var.linode_vpn_gateway_public_ip
  type       = "ipsec.1"
  tags       = { Name = "vpn-test-linode-cgw" }
}

resource "aws_vpn_connection" "main" {
  vpn_gateway_id      = aws_vpn_gateway.main.id
  customer_gateway_id = aws_customer_gateway.linode.id
  type                = "ipsec.1"
  static_routes_only  = true
}

resource "aws_vpn_connection_route" "linode_vpc" {
  vpn_connection_id      = aws_vpn_connection.main.id
  destination_cidr_block = var.linode_vpc_cidr
}

resource "aws_vpn_gateway_route_propagation" "test" {
  vpn_gateway_id = aws_vpn_gateway.main.id
  route_table_id = aws_route_table.test.id
}
