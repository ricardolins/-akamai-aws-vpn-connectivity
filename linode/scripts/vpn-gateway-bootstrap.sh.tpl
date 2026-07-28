#!/bin/bash
# Rendered by Terraform and passed as Linode instance user_data. Runs once via
# cloud-init on first boot. Prepares this box to terminate the AWS Site-to-Site
# VPN tunnel, but does NOT write the actual tunnel config (swanctl.conf) -
# that depends on the PSK and tunnel IPs AWS generates when the VPN Connection
# is created in aws/, which doesn't exist yet at this point. Run
# scripts/configure-tunnel.sh (repo root) after applying aws/ to finish the
# setup over SSH.
set -euxo pipefail

AWS_VPC_CIDR="${aws_vpc_cidr}"
LINODE_VPC_CIDR="${vpc_subnet_cidr}"

# Without this, `apt-get install iptables-persistent` hangs forever on an
# interactive debconf prompt ("Save current IPv4 rules?") that cloud-init has
# no TTY to answer - found the hard way: the very first apply left apt-get
# stuck holding the dpkg lock for a full day, blocking every later install.
export DEBIAN_FRONTEND=noninteractive
echo 'iptables-persistent iptables-persistent/autosave_v4 boolean true' | debconf-set-selections
echo 'iptables-persistent iptables-persistent/autosave_v6 boolean true' | debconf-set-selections

apt-get update -y
# strongswan-swanctl (not just strongswan/strongswan-starter): Ubuntu 24.04's
# strongswan-starter package doesn't load the "stroke"/"vici" charon plugins
# until strongswan-swanctl is present - without it, ipsec.conf parses fine
# but starter can never actually reach charon to establish anything (no
# control socket at all), and swanctl.conf can't be loaded either. Installing
# both from first boot (instead of adding swanctl later) avoids a restart.
apt-get install -y -o Dpkg::Options::="--force-confold" \
  strongswan strongswan-swanctl strongswan-pki libcharon-extra-plugins iptables-persistent

# Let this box route packets between the tunnel and the VPC interface.
sed -i 's/^#net.ipv4.ip_forward=1/net.ipv4.ip_forward=1/' /etc/sysctl.conf
grep -q '^net.ipv4.ip_forward=1' /etc/sysctl.conf || echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf
sysctl -p

# Masquerade traffic coming from AWS (through the tunnel) once it reaches the
# VPC subnet, so it appears to LKE nodes as coming from this gateway's own
# VPC IP. This is what lets AWS reach the cluster WITHOUT adding any custom
# routes on the LKE nodes themselves (which Terraform/cloud-init can't reach
# into, since LKE manages node provisioning, not us).
iptables -t nat -A POSTROUTING -s "$AWS_VPC_CIDR" -d "$LINODE_VPC_CIDR" -j MASQUERADE
netfilter-persistent save

# There is no separate "strongswan.service" unit on Ubuntu 24.04 - swanctl/
# vici talks to the same charon process this one launches.
systemctl enable strongswan-starter
echo "Bootstrap done. Run scripts/configure-tunnel.sh after aws/ is applied to finish the IPsec config."
