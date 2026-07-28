# akamai-aws-vpn-connectivity

Test: reach a Kubernetes (LKE Enterprise) inference-style endpoint on Akamai
Cloud (Linode) **privately** from an AWS workload, without going over the
public internet as a plaintext/exposed connection.

**Context**: Akamai/Linode has no managed VPN or private-link service (no
Direct Connect / interconnect equivalent to reach AWS) - confirmed by
research, not assumption. The only option is a self-managed VPN box on the
Linode side, paired with AWS's own **Site-to-Site VPN** (managed on the AWS
side). This repo is that setup, built fresh and independent of any other
project's infrastructure/state.

This is a **first connectivity test**: one VPN gateway (not the redundant
2-box/BGP design), static routing (not BGP), single tunnel. Status: **working
end to end** - an AWS EC2 instance reaches the LKE cluster's target app over
the tunnel by private IP, confirmed. See
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the redundancy/DNS/dynamic-backend-discovery
discussion that applies once you want to harden this, and
[docs/BUILD_LOG.md](docs/BUILD_LOG.md) for every real problem hit getting
here (12 of them) with root cause and fix - several are platform quirks
worth knowing before repeating this build (Linode firewall rejecting ESP,
strongSwan stroke vs vici on Ubuntu 24.04, a cloud-init script that silently
hung for a full day on an interactive apt prompt, etc).

## Architecture

```
AWS (sa-east-1)                              Akamai Cloud (br-gru)
┌─────────────────────────┐                  ┌──────────────────────────────┐
│ VPC 10.0.0.0/16          │                  │ VPC 10.4.0.0/14              │
│  EC2 test instance       │   Site-to-Site   │  strongSwan VPN gateway      │
│  (10.0.1.x)              │◄────VPN(IPsec)──►│  (public IP + 10.4.0.10)     │
│                          │   static route   │        │                    │
│  Virtual Private Gateway │   for 10.4.0.0/14│  MASQUERADE into VPC ──┐     │
└─────────────────────────┘                  │                        ▼     │
                                              │  LKE Enterprise cluster      │
                                              │  nginx (NodePort :30080)     │
                                              └──────────────────────────────┘
```

Why MASQUERADE and not routes on the LKE nodes: Terraform/cloud-init can't
push custom routes into LKE-managed node OS. Instead, the VPN gateway
masquerades AWS-originated traffic to its own VPC IP once it reaches the
Linode VPC, so LKE nodes just see "another VPC member" and reply normally -
no node-side changes needed.

## Cost

- LKE **Enterprise** tier: **+$300/mo flat**, required to join a VPC (standard
  LKE cannot).
- 2x `g6-standard-2` LKE nodes + 1x `g6-standard-1` VPN gateway (Linode).
- AWS: VPN Connection (~$0.05/hr), 1x `t3.micro` EC2, VPC/IGW (free).

Destroy both sides (`terraform destroy` in `linode/` and `aws/`) when done
testing.

## Prerequisites

- `terraform`, `kubectl`, `aws` CLI (already authenticated: `aws sts get-caller-identity`)
- An Akamai Cloud / Linode Personal Access Token
- An SSH key pair for the Linode VPN gateway and the AWS EC2 test instance

## 1. Provision the Linode side

```bash
cd linode
cp terraform.tfvars.example terraform.tfvars   # fill in ssh keys, admin CIDRs
export TF_VAR_linode_token=...
terraform init
terraform plan
terraform apply
```

Deploy the target app:

```bash
terraform output -raw kubeconfig | base64 -d > ../kubeconfig.yaml
export KUBECONFIG=$(pwd)/../kubeconfig.yaml
kubectl apply -f ../k8s/target-app.yaml
kubectl -n vpn-test get pods -w   # wait for both replicas Ready
kubectl get nodes -o wide         # note a node's VPC-internal IP for later testing
```

## 2. Provision the AWS side

```bash
cd ../aws
cp terraform.tfvars.example terraform.tfvars
# linode_vpn_gateway_public_ip: fill in with:
#   (cd ../linode && terraform output -raw vpn_gateway_public_ip)
terraform init
terraform plan
terraform apply
```

## 3. Tighten the Linode firewall to AWS's real tunnel IPs

The Linode firewall doesn't allow any IPsec traffic yet (see `linode/network.tf` -
AWS's tunnel IPs weren't known until now).

```bash
cd ../aws
terraform output tunnel1_address   # and tunnel2_address
```

Add both as `/32`s to `linode/terraform.tfvars`:

```hcl
allowed_ipsec_cidrs = ["<tunnel1_address>/32", "<tunnel2_address>/32"]
```

```bash
cd ../linode
terraform apply
```

## 4. Configure the tunnel itself

```bash
cd ..
./scripts/configure-tunnel.sh
```

This pulls the exact IKE/IPsec parameters AWS generated for this connection
(not guessed values - AWS is picky about matching one of its supported
proposals) and pushes the strongSwan config to the Linode gateway over SSH.

## 5. Test

Check tunnel state from the AWS side:

```bash
cd aws
aws ec2 describe-vpn-connections --region "$(terraform output -raw aws_region)" \
  --vpn-connection-ids "$(terraform output -raw vpn_connection_id)" \
  --query 'VpnConnections[0].VgwTelemetry'
# Both tunnels should show "UP" (may take a minute after configure-tunnel.sh)
```

From the AWS EC2 test instance, reach the LKE target **through the tunnel**,
by IP only - no public exposure involved:

```bash
ssh -i <your-key> ubuntu@"$(terraform output -raw test_instance_public_ip)"
# from inside the EC2 instance:
curl http://<an-LKE-node-VPC-IP>:30080/
# should return the "Reached the Akamai LKE cluster via the AWS<->Linode VPN tunnel" page
```

## Troubleshooting

- **Tunnel stays DOWN**: check `swanctl --list-sas` on the Linode gateway
  (SSH in) and compare against the AWS console's tunnel status page - a
  proposal mismatch is the most common cause; `configure-tunnel.sh` pulls
  AWS's real parameters specifically to avoid this.
- **`ipsec status`/`systemctl restart strongswan-starter` don't do anything,
  no SAs ever appear**: Ubuntu 24.04's `strongswan-starter` package doesn't
  include the "stroke" control plugin, so the classic `ipsec.conf` +
  `ipsec` CLI can never actually reach charon - confirmed by `ip xfrm state`
  staying empty and the AWS tunnel telemetry stuck on `DOWN` no matter how
  many times the service was restarted. Use `strongswan-swanctl` +
  `/etc/swanctl/swanctl.conf` + `swanctl --load-all` / `--initiate` instead
  (what `configure-tunnel.sh` actually does).
- **Tunnel UP but no traffic reaches the LKE node**: check
  `iptables -t nat -L POSTROUTING -v` on the gateway for the MASQUERADE rule
  hit count, and confirm the AWS route table has the propagated route for
  `10.4.0.0/14` (`aws_vpn_gateway_route_propagation` in `aws/vpn.tf`).
- **kubectl hangs/times out**: if your machine has IPv6, the LKE Enterprise
  ACL needs your IPv6 too (`admin_ssh_cidr_v6`) - see the sibling
  `storage-akamai-cloud-llm` project's docs for why (Go's HTTP client prefers
  IPv6, silently hangs instead of failing cleanly if it's blocked).
- **NodePort works from inside the cluster but times out from another VPC
  member (found the hard way)**: the official
  [LKE firewall-details doc](https://techdocs.akamai.com/cloud-computing/docs/lke-network-firewall-details)
  lists kubelet/Calico-BGP/Typha/NodeBalancer ports, but doesn't mention
  Calico's cross-node pod encapsulation traffic. Without allowing
  **IPENCAP** (IP-in-IP) and **UDP 4789** (VXLAN) between VPC members,
  requests that land on the node hosting the target pod succeed instantly,
  while requests kube-proxy forwards to a pod on a *different* node
  hard-timeout - looks like flaky networking, is actually a missing
  protocol in the firewall (see `linode/network.tf`).

## Tearing down

```bash
cd aws && terraform destroy
cd ../linode && terraform destroy
```
