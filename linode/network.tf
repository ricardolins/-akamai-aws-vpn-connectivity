# Fresh, self-contained VPC for this test - independent of any other project's
# VPC/state. Shared by the LKE Enterprise cluster and the strongSwan VPN gateway.
resource "linode_vpc" "main" {
  label       = "${var.cluster_label}-vpc"
  region      = var.region
  description = "VPC for AWS<->Akamai VPN connectivity test"
}

resource "linode_vpc_subnet" "main" {
  vpc_id = linode_vpc.main.id
  label  = "${var.cluster_label}-subnet"
  ipv4   = var.vpc_subnet_cidr
}

locals {
  # IPsec ports are intentionally NOT open until var.allowed_ipsec_cidrs is set:
  # AWS's tunnel outside IPs aren't known until the aws/ Terraform creates the
  # VPN Connection (chicken-and-egg - the Customer Gateway on the AWS side
  # needs this instance's public IP first). Populate var.allowed_ipsec_cidrs
  # with the two AWS tunnel outside IPs (from `terraform output` in aws/) and
  # re-apply once they exist.
  # No raw ESP (protocol 50) rule: Linode's Cloud Firewall only accepts
  # ALL/TCP/UDP/ICMP/IPENCAP - ESP is rejected by the API even though the
  # provider's schema allows arbitrary 0-255 protocol numbers. Worked around
  # by forcing strongSwan to encapsulate ESP inside UDP/4500 (NAT-T) instead
  # of using raw ESP - see scripts/configure-tunnel.sh's forceencaps=yes.
  ipsec_rules = length(var.allowed_ipsec_cidrs) == 0 ? [] : [
    { label = "allow-ipsec-ike", protocol = "UDP", ports = "500" },
    { label = "allow-ipsec-nat-t", protocol = "UDP", ports = "4500" },
  ]
}

resource "linode_firewall" "vpn_gateway" {
  label           = "${var.cluster_label}-vpn-gw-fw"
  inbound_policy  = "DROP"
  outbound_policy = "ACCEPT"

  dynamic "inbound" {
    for_each = local.ipsec_rules
    content {
      label    = inbound.value.label
      action   = "ACCEPT"
      protocol = inbound.value.protocol
      ports    = inbound.value.ports
      ipv4     = var.allowed_ipsec_cidrs
    }
  }

  inbound {
    label    = "allow-ssh"
    action   = "ACCEPT"
    protocol = "TCP"
    ports    = "22"
    ipv4     = [var.admin_ssh_cidr]
  }

  linodes = [linode_instance.vpn_gateway.id]
}

# Attached to the LKE node pool (lke.tf) via pool.firewall_id. Without this,
# the target app's NodePort (30080, k8s/target-app.yaml) would be reachable
# on every node's PUBLIC IP to anyone on the internet - LKE nodes get public
# IPs by default and Linode has no separate "private-only node" option.
# Rules are the documented minimum LKE needs to keep functioning
# (https://techdocs.akamai.com/cloud-computing/docs/lke-network-firewall-details),
# plus this VPC's CIDR alongside the legacy shared-network ranges since the
# docs don't clarify which one a VPC-attached (Enterprise) cluster actually
# uses internally - including both is a safe superset, not a narrowing.
resource "linode_firewall" "lke_nodes" {
  label           = "${var.cluster_label}-lke-nodes-fw"
  inbound_policy  = "DROP"
  outbound_policy = "ACCEPT"

  inbound {
    label    = "allow-kubelet-healthz"
    action   = "ACCEPT"
    protocol = "TCP"
    ports    = "10250,10256"
    ipv4     = ["192.168.128.0/17", var.vpc_subnet_cidr]
  }

  inbound {
    label    = "allow-wireguard-kubectl-proxy"
    action   = "ACCEPT"
    protocol = "UDP"
    ports    = "51820"
    ipv4     = ["192.168.128.0/17", var.vpc_subnet_cidr]
  }

  inbound {
    label    = "allow-calico-bgp"
    action   = "ACCEPT"
    protocol = "TCP"
    ports    = "179"
    ipv4     = ["192.168.128.0/17", var.vpc_subnet_cidr]
  }

  inbound {
    label    = "allow-calico-typha"
    action   = "ACCEPT"
    protocol = "TCP"
    ports    = "5473"
    ipv4     = ["192.168.128.0/17", var.vpc_subnet_cidr]
  }

  # IP-in-IP (protocol 4) - Calico's default encapsulation for cross-node pod
  # traffic. Missing this made same-node NodePort requests work fine but
  # cross-node ones fail outright (kube-proxy forwarding to a pod on the
  # other node needs this) - not in the official firewall-details doc's
  # port list, found by observing ~intermittent NodePort failures correlate
  # with which node happened to serve the request.
  inbound {
    label    = "allow-calico-ipip"
    action   = "ACCEPT"
    protocol = "IPENCAP"
    ipv4     = ["192.168.128.0/17", var.vpc_subnet_cidr]
  }

  # VXLAN - Calico's alternative cross-node encapsulation mode. Residual
  # intermittent NodePort failures persisted after adding IPENCAP alone,
  # suggesting the cluster uses a mix of both (or VXLAN specifically for
  # some traffic classes).
  inbound {
    label    = "allow-calico-vxlan"
    action   = "ACCEPT"
    protocol = "UDP"
    ports    = "4789"
    ipv4     = ["192.168.128.0/17", var.vpc_subnet_cidr]
  }

  # NodePort range - this is what actually gates access to k8s/target-app.yaml
  # (fixed nodePort 30080). Only the NodeBalancer health-check range and this
  # VPC (i.e. the VPN gateway's masqueraded traffic) can reach it - never
  # 0.0.0.0/0.
  inbound {
    label    = "allow-nodeport-tcp"
    action   = "ACCEPT"
    protocol = "TCP"
    ports    = "30000-32767"
    ipv4     = ["192.168.255.0/24", var.vpc_subnet_cidr]
  }

  inbound {
    label    = "allow-nodeport-udp"
    action   = "ACCEPT"
    protocol = "UDP"
    ports    = "30000-32767"
    ipv4     = ["192.168.255.0/24", var.vpc_subnet_cidr]
  }
}
