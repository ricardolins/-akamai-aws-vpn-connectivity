#!/usr/bin/env bash
# Run AFTER both `terraform apply` (linode/ and aws/) have succeeded.
#
# Pulls the exact IPsec parameters AWS generated for this VPN Connection
# (via `aws ec2 describe-vpn-connections` - the same XML the AWS console lets
# you download as a "Generic Vendor" config) instead of guessing IKE/IPsec
# proposal values, which AWS is picky about matching. Writes strongSwan's
# config for Tunnel 1 only (this is a single-tunnel first test, not the
# redundant 2-tunnel/2-box setup discussed for production) and pushes it to
# the Linode VPN gateway over SSH.
#
# Uses swanctl/vici, not the classic ipsec.conf/stroke interface: Ubuntu
# 24.04's strongswan-starter package doesn't ship the "stroke" plugin, so
# `ipsec.conf` + `systemctl restart strongswan-starter` silently never
# actually establishes anything (starter can't reach charon at all without
# stroke or vici loaded) - found by checking `ip xfrm state` (empty) and the
# AWS tunnel telemetry (stuck DOWN) after the first attempt.
set -euo pipefail

SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

VPN_GATEWAY_IP=$(cd "$REPO_ROOT/linode" && terraform output -raw vpn_gateway_public_ip)
LINODE_VPC_CIDR=$(cd "$REPO_ROOT/linode" && terraform output -raw vpc_subnet_cidr)
VPN_CONNECTION_ID=$(cd "$REPO_ROOT/aws" && terraform output -raw vpn_connection_id)
AWS_VPC_CIDR=$(cd "$REPO_ROOT/aws" && terraform output -raw vpc_cidr)
AWS_REGION=$(cd "$REPO_ROOT/aws" && terraform output -raw aws_region)

echo "Fetching AWS-generated tunnel config for $VPN_CONNECTION_ID in $AWS_REGION..."
CGW_XML=$(aws ec2 describe-vpn-connections --region "$AWS_REGION" \
  --vpn-connection-ids "$VPN_CONNECTION_ID" \
  --query 'VpnConnections[0].CustomerGatewayConfiguration' \
  --output text)

python3 - "$CGW_XML" <<'PYEOF' > /tmp/tunnel-params.env
import sys, xml.etree.ElementTree as ET

root = ET.fromstring(sys.argv[1])
tunnel = root.find("./ipsec_tunnel")  # first tunnel

def text(path):
    el = tunnel.find(path)
    return el.text if el is not None else ""

# AWS's XML values ("aes-128-cbc", "hmac-sha1-96", "group2") don't match
# strongSwan's proposal syntax ("aes128", "sha1", "modp1024") directly.
ENC_MAP = {"aes-128-cbc": "aes128", "aes-256-cbc": "aes256"}
INTEG_MAP = {"sha1": "sha1", "hmac-sha1-96": "sha1", "sha2-256": "sha256"}
DH_MAP = {"group2": "modp1024", "group14": "modp2048", "group19": "ecp256", "group20": "ecp384"}

def strongswan_proposal(enc, integ, dh):
    e = ENC_MAP.get(enc, enc)
    i = INTEG_MAP.get(integ, integ)
    d = DH_MAP.get(dh, dh)
    return f"{e}-{i}-{d}"

ike_proposal = strongswan_proposal(
    text("ike/encryption_protocol"), text("ike/authentication_protocol"), text("ike/perfect_forward_secrecy")
)
esp_proposal = strongswan_proposal(
    text("ipsec/encryption_protocol"), text("ipsec/authentication_protocol"), text("ipsec/perfect_forward_secrecy")
)

print(f'AWS_TUNNEL_OUTSIDE_IP={text("vpn_gateway/tunnel_outside_address/ip_address")}')
print(f'PSK={text("ike/pre_shared_key")}')
print(f'IKE_PROPOSAL={ike_proposal}')
print(f'IKE_LIFETIME={text("ike/lifetime")}')
print(f'ESP_PROPOSAL={esp_proposal}')
print(f'IPSEC_LIFETIME={text("ipsec/lifetime")}')
PYEOF

# shellcheck disable=SC1091
source /tmp/tunnel-params.env
rm -f /tmp/tunnel-params.env

echo "AWS tunnel outside IP: $AWS_TUNNEL_OUTSIDE_IP"
echo "IKE proposal: $IKE_PROPOSAL"
echo "ESP proposal: $ESP_PROPOSAL"

SWANCTL_CONF=$(cat <<EOF
connections {
    aws-tunnel1 {
        version = 1
        local_addrs  = $VPN_GATEWAY_IP
        remote_addrs = $AWS_TUNNEL_OUTSIDE_IP
        proposals = $IKE_PROPOSAL
        rekey_time = ${IKE_LIFETIME}s
        # Linode's Cloud Firewall can't allow raw ESP (protocol 50), only
        # ALL/TCP/UDP/ICMP/IPENCAP - force ESP-in-UDP/4500 (NAT-T) so the
        # data plane rides on a port the firewall actually supports.
        encap = yes
        local {
            auth = psk
            id = $VPN_GATEWAY_IP
        }
        remote {
            auth = psk
            id = $AWS_TUNNEL_OUTSIDE_IP
        }
        children {
            aws-tunnel1 {
                local_ts  = $LINODE_VPC_CIDR
                remote_ts = $AWS_VPC_CIDR
                esp_proposals = $ESP_PROPOSAL
                life_time = ${IPSEC_LIFETIME}s
                start_action = start
                dpd_action = restart
            }
        }
    }
}

secrets {
    ike-aws-tunnel1 {
        id-1 = $VPN_GATEWAY_IP
        id-2 = $AWS_TUNNEL_OUTSIDE_IP
        secret = "$PSK"
    }
}
EOF
)

echo "Pushing config to $VPN_GATEWAY_IP..."
ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new "root@$VPN_GATEWAY_IP" bash -s <<EOF
set -e
DEBIAN_FRONTEND=noninteractive apt-get install -y strongswan-swanctl -o Dpkg::Options::="--force-confold" >/dev/null
# strongswan-starter.service refuses to start charon at all without an
# ipsec.conf it can open ("unable to start strongSwan -- fatal errors in
# config") - found by deleting it outright and watching the service fail.
# An empty "config setup" with no conn blocks is enough; swanctl.conf is
# what actually defines the tunnel from here on.
cat > /etc/ipsec.conf <<'IPSECCONF'
config setup
IPSECCONF
rm -f /etc/ipsec.secrets
mkdir -p /etc/swanctl/conf.d
cat > /etc/swanctl/swanctl.conf <<'CONF'
$SWANCTL_CONF
CONF
chmod 600 /etc/swanctl/swanctl.conf
# There is no separate "strongswan.service" on Ubuntu 24.04 - swanctl/vici
# talks to the same charon process strongswan-starter launches, it just
# needs a restart after strongswan-swanctl is installed so charon picks up
# the vici plugin (not loaded on first boot before this package existed).
systemctl restart strongswan-starter
sleep 2
swanctl --load-all
sleep 2
swanctl --initiate --child aws-tunnel1 || true
sleep 2
swanctl --list-sas
EOF

echo "Done. Check tunnel status on AWS with:"
echo "  aws ec2 describe-vpn-connections --region $AWS_REGION --vpn-connection-ids $VPN_CONNECTION_ID --query 'VpnConnections[0].VgwTelemetry'"
