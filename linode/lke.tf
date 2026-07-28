# tier = "enterprise" is what lets this cluster join a VPC directly
# (vpc_id/subnet_id) - standard LKE cannot join a VPC at all. Costs an extra
# ~$300/mo flat on top of node resources. high_availability and
# control_plane.acl are both mandatory for this tier.
resource "linode_lke_cluster" "vpn_test" {
  label       = var.cluster_label
  k8s_version = var.enterprise_k8s_version
  region      = var.region
  tier        = "enterprise"

  vpc_id    = linode_vpc.main.id
  subnet_id = linode_vpc_subnet.main.id

  pool {
    type        = var.node_type
    count       = var.node_count
    firewall_id = linode_firewall.lke_nodes.id
  }

  control_plane {
    high_availability = true

    acl {
      enabled = true
      addresses {
        ipv4 = [var.admin_ssh_cidr]
        ipv6 = [var.admin_ssh_cidr_v6]
      }
    }
  }
}
