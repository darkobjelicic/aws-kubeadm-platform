# AWS Infrastructure Setup

Everything Terraform provisions before any manual OS-level work begins (`02-kubeadm-install.md` onward). Two roots, applied in order: `infrastructure/networking/` (VPC, subnets, NAT, security groups, flow logs), then `infrastructure/compute/` (the three cluster instances, reading the first root's outputs via `terraform_remote_state`). Both use S3 remote state with `use_lockfile = true` - no local state for either.

## 1. Network layout

```hcl
aws_vpc.cluster               172.16.0.0/16
aws_subnet.cluster_public     172.16.0.0/24   eu-central-1a   (NAT instance)
aws_subnet.cluster_private    172.16.1.0/24   eu-central-1a   (control plane + workers)
```

Single AZ, deliberately - a single control-plane node has no real HA regardless of AZ spread, so multi-AZ here would be cosmetic. `172.16.0.0/16` was picked specifically to not collide with Calico's pod CIDR (`192.168.0.0/16`) or the service CIDR (`10.96.0.0/12`), so changing CNI plugins later never requires re-checking for overlap.

Routing:

```hcl
aws_route_table.cluster_public   0.0.0.0/0 -> aws_internet_gateway.cluster
aws_route_table.cluster_private  0.0.0.0/0 -> aws_instance.cluster_nat.primary_network_interface_id
```

The private route targets the NAT instance's **ENI**, not its IP. That's what makes the route survive a stop/start cycle untouched - the ENI ID is stable for the life of the instance; only a replace (not a restart) would break it.

## 2. NAT instance

A `t4g.micro` running Amazon Linux 2023 - a different OS family from the cluster nodes, on purpose. NAT has no dependency on anything Kubernetes-related, so there's no reason to match the cluster's Ubuntu image; AL2023 is AWS's own minimal, patched base.

```hcl
resource "aws_instance" "cluster_nat" {
  source_dest_check = false
  lifecycle {
    ignore_changes = [ami]
  }
}
```

`source_dest_check = false` is required for any instance that forwards traffic not addressed to itself - without it, the ENI silently drops packets whose source/destination isn't its own registered IP (the same mechanism, elsewhere, that broke Calico's pod routing - see `03-calico-install.md`).

`ignore_changes = [ami]` exists because the AMI data source always resolves to "most recent AL2023 arm64 image." Without this, every `terraform plan` would propose replacing a perfectly healthy instance just because AWS published a newer AMI since the last apply.

NAT behavior itself is OS-level, not something Terraform can configure directly - it's set up via `user_data` (`nat-init.sh`):

```bash
net.ipv4.ip_forward = 1          # via /etc/sysctl.d
PRIMARY_IFACE=$(ip -o -4 route show to default | awk '{print $5}')
# nftables table ip nat { chain POSTROUTING { ... oifname "$PRIMARY_IFACE" masquerade } }
systemctl enable --now nftables
```

The interface name is detected at boot rather than hardcoded to `eth0` - Nitro instances use predictable `ens`/`ena`-style names, and assuming `eth0` would silently break NAT on an instance type where it doesn't apply. `nftables`, not `iptables` - AL2023's native backend.

**Hard-won fact:** `user_data` is not re-executed by cloud-init on an existing instance - only on first boot. A plain `aws_instance.user_data` diff shows up in `terraform plan` but does nothing functionally on apply. `user_data_replace_on_change = true` is required to actually force a replace (and therefore a real cloud-init re-run) whenever the script changes.

## 3. SSM access - no SSH anywhere

No SSH key pair exists in this project. Every instance (NAT and all 3 cluster nodes) gets its own IAM role, each with `AmazonSSMManagedInstanceCore` attached both as a regular policy **and** as the role's `permissions_boundary` - belt and suspenders: the boundary caps what the role could ever do even if a broader policy got attached to it by mistake later.

```hcl
resource "aws_iam_role" "node_ssm" {
  permissions_boundary = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}
resource "aws_iam_role_policy_attachment" "node_ssm" {
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}
```

AL2023 (the NAT instance) ships a working SSM agent out of the box. Ubuntu 24.04 (the cluster nodes) ships it as a **snap** package instead, which is less reliable for registration under automated bring-up. `ssm-agent-init.sh` removes the snap package and installs AWS's own `.deb` build directly:

```bash
snap remove amazon-ssm-agent
rm -rf /var/lib/amazon/ssm/registration
wget https://s3.eu-central-1.amazonaws.com/amazon-ssm-eu-central-1/latest/debian_arm64/amazon-ssm-agent.deb
dpkg -i amazon-ssm-agent.deb
systemctl enable --now amazon-ssm-agent
```

This is why the NAT instance and the cluster instances use two different `user_data` scripts (`nat-init.sh` vs. `ssm-agent-init.sh`) despite both existing only to reach a working state for SSM/NAT respectively - they start from different base images with different gaps to fill.

Every instance also sets `metadata_options { http_tokens = "required" }` - IMDSv2 enforced unconditionally, not left as a default that could be toggled off later.

## 4. Compute - control plane and workers

`infrastructure/compute/` reads the previous root's state instead of hardcoding anything:

```hcl
data "terraform_remote_state" "networking" {
  backend = "s3"
  config = { bucket = "devopsgeek-tfstate-942893240157", key = "kubeadm-platform/networking/terraform.tfstate" }
}
```

```hcl
control plane   t4g.medium   (2 vCPU / 4GB - kubeadm's bare 2GB floor was judged too tight)
worker x2       t4g.small    (2 vCPU / 2GB - meets kubeadm's minimum)
```

Graviton (`t4g`) across every instance in this project, NAT included - roughly 20% cheaper than `t3`/`t3a` for workloads that don't care about CPU architecture, which kubeadm/containerd/Calico don't.

Ubuntu 24.04 LTS ARM64, Canonical's official account (`099720109477`) - a separate AMI data source from the NAT's AL2023 one, chosen specifically for the cluster nodes' apt-based kubeadm/kubelet/kubectl ecosystem (see `02-kubeadm-install.md`).

```hcl
source_dest_check = false   # same reasoning as NAT, different trigger: Calico same-subnet pod routing
root_block_device { encrypted = true, volume_size = 20 }
```

Outputs feed directly into the manual bring-up steps:

```hcl
output "control_plane_private_ip" { value = aws_instance.control_plane.private_ip }
output "worker_private_ips"       { value = aws_instance.worker[*].private_ip }
```

`control_plane_private_ip` is what `kubeadm init --apiserver-advertise-address=...` in `02-kubeadm-install.md` actually uses - the node has no public IP, so kubeadm can't infer the right interface on its own.

## 5. Security groups - current state

By the time Calico is installed (`03-calico-install.md`), node-to-node traffic between `control_plane` and `worker` security groups is fully open (`ip_protocol = "-1"`, both cross-referencing and self-referencing) rather than enumerated port-by-port. That consolidation - and the four rounds of debugging that led to it - is documented where it happened, in `03-calico-install.md`. The `nat` security group follows the same pattern: `-1` ingress from both cluster security groups, unrestricted egress to `0.0.0.0/0` (its entire job is forwarding arbitrary outbound traffic on the cluster's behalf).

## 6. Flow logs

`aws_flow_log` ships `ALL` traffic (accepted and rejected) to an S3 bucket in a separate, centralized log-archive AWS account - not this project's own account. Keeps network audit evidence out of reach of anyone who only has access to the workload account itself.
