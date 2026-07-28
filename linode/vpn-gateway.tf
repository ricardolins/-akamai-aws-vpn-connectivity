# strongSwan box terminating the AWS Site-to-Site VPN tunnel on the Linode
# side. This only installs and prepares strongSwan (packages, IP forwarding,
# NAT so pods in the VPC can reply back through the tunnel) - the actual
# tunnel config (ipsec.conf/ipsec.secrets) can't be known until the aws/
# Terraform creates the VPN Connection and generates the PSK + tunnel IPs.
# Run scripts/configure-tunnel.sh (see repo root) after that, to push the
# real config over SSH.

locals {
  # Statically assigned so it's known ahead of apply, referenced by both the
  # AWS-side route tables and the LKE cluster's own VPC placement.
  vpn_gateway_vpc_ip = cidrhost(var.vpc_subnet_cidr, 10)
}

resource "linode_instance" "vpn_gateway" {
  label  = "${var.cluster_label}-vpn-gw"
  region = var.region
  type   = var.vpn_gateway_type
  image  = "linode/ubuntu24.04"
  booted = true

  authorized_keys = var.ssh_authorized_keys

  # Public interface stays primary so inbound IPsec (and SSH) get their
  # return traffic back out the public interface - the same routing bug
  # documented in the sibling storage-akamai-cloud-llm project when the VPC
  # interface was left primary instead.
  interface {
    purpose = "public"
    primary = true
  }

  interface {
    purpose   = "vpc"
    subnet_id = linode_vpc_subnet.main.id

    ipv4 {
      vpc = local.vpn_gateway_vpc_ip
    }
  }

  metadata {
    user_data = base64encode(templatefile("${path.module}/scripts/vpn-gateway-bootstrap.sh.tpl", {
      aws_vpc_cidr    = var.aws_vpc_cidr
      vpc_subnet_cidr = var.vpc_subnet_cidr
    }))
  }
}
