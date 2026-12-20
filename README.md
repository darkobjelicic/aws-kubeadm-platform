# aws-kubeadm-platform

A Kubernetes cluster bootstrapped by hand with `kubeadm` on AWS EC2 - no EKS, no managed control plane. Built to understand exactly what a managed Kubernetes offering abstracts away, one layer at a time: the container runtime, the CNI data plane, certificate rotation, version skew during upgrades, and the AWS networking internals (ENI source/destination checks, security groups) that a managed service would otherwise hide.

## Architecture

```
Internet
   |
[ Internet Gateway ]
   |
[ NAT instance ]  (public subnet, t4g.nano, stoppable - not a NAT Gateway)
   |  (outbound only)
   v
+----------------------------------------------------------+
|  Private subnet, single AZ (172.16.1.0/24)                |
|                                                            |
|   [ control-plane ]     [ worker-1 ]     [ worker-2 ]     |
|      t4g.medium           t4g.small        t4g.small      |
|                                                            |
|   Pod network (Calico, VXLANCrossSubnet): 192.168.0.0/16  |
|   No public IPs, no SSH, no bastion host                  |
+----------------------------------------------------------+
```

All access - shell, `kubectl` - goes through **AWS SSM Session Manager**. There is no SSH key, no bastion host, and no inbound rule on any node's security group. This isn't a simplification; it's a smaller attack surface by construction.

**Single AZ is a deliberate tradeoff, not an oversight:** a single control-plane node has no real HA regardless of AZ placement, so spreading across AZs here would be cosmetic. Multi-control-plane HA (stacked etcd) is a legitimate future exercise, out of scope for this version.

## Interesting problems solved

**A four-layer CNI network failure, diagnosed from first principles.** Calico came up with pods stuck `NotReady` for reasons that got progressively less obvious: a CNI version whose "native CRD" mode needed a beta feature gate this cluster doesn't serve, then a missing BGP port, then a missing VXLAN/Typha port, then AWS silently dropping packets at the hypervisor level because of `source_dest_check`. Each layer was invisible until the one below it was fixed, and the AWS-level drop was confirmed, not guessed, by running `tcpdump` on the destination node while pinging from the source: zero packets captured proved the drop was happening above the OS. Full chain in [`docs/03-calico-install.md`](docs/03-calico-install.md).

**Security group design: mutual trust over port whack-a-mole.** After the fourth narrow port rule in a row, the real fix wasn't a fifth rule - it was recognizing that nodes in the same CNI mesh already fully trust each other by design (a compromised node already has overlay-network and BGP-route access, independent of the security group). Consolidated all node-to-node traffic into one `ip_protocol = "-1"` rule per direction instead. The cluster-to-outside boundary stays narrow; pod-level restriction inside the cluster is `NetworkPolicy`'s job, not the security group's. See [`docs/03-calico-install.md`](docs/03-calico-install.md#3-debug-chain---aws-networking-four-layers).

**Version-skew-correct `kubeadm upgrade`.** Kubernetes version is deliberately pinned a couple of minors behind latest specifically to practice upgrading one minor at a time - kubeadm doesn't support skipping. The control plane is always upgraded before any worker: a worker's kubelet running a newer minor than `kube-apiserver` is an unsupported state that won't necessarily fail loudly on a single-minor jump, which is exactly what makes it easy to get wrong unnoticed. See [`docs/04-kubeadm-upgrade.md`](docs/04-kubeadm-upgrade.md).

**CI/CD with no static AWS credentials.** GitHub Actions assumes scoped IAM roles via OIDC federation - a read-only plan role for PRs, an apply role gated behind a manual approval environment for pushes to `main`. The trust policy's `sub` claim had to be decoded from a real token rather than assumed, since GitHub's newer "immutable" `sub` format differs from the classic one most examples still show.

## Stack

| Layer | Tool |
|---|---|
| Infrastructure | Terraform, modular roots (`networking`, `compute`, `iam`, `github-oidc`), remote state in S3 |
| Compute | AWS EC2, Graviton (`t4g`), Ubuntu 24.04 LTS ARM64 |
| Access | AWS SSM Session Manager (no SSH) |
| Orchestration | Kubernetes via `kubeadm`, manual bring-up |
| CNI | Calico (chosen over Flannel specifically for `NetworkPolicy` support) |
| CI/CD | GitHub Actions, OIDC federation (no long-lived credentials) |

## Repository layout

```
infrastructure/
  networking/     VPC, subnets, routing, NAT instance, security groups, flow logs
  compute/        control-plane + worker EC2 instances, SSM instance profile
  iam/            reserved for CI-manageable IAM beyond the SSM instance profile
  github-oidc/    OIDC provider + CI roles - applied manually by design, never through CI itself
docs/             numbered in the order the work was actually done
```

## Cost control

- Graviton (`t4g`) over `t3`/`t3a` - roughly 20% cheaper for architecture-agnostic workloads.
- A `t4g.nano` NAT **instance**, not a NAT Gateway - a Gateway bills hourly whether used or not and can't be stopped; the instance stops along with everything else between sessions.
- All instances are stopped outside active work sessions, via a narrowly-scoped `cluster-startstop.yml` GitHub Actions workflow.

## Docs

1. [`docs/00-branching.md`](docs/00-branching.md) - git branching strategy, `main` protection rules.
2. [`docs/01-infrastructure-setup.md`](docs/01-infrastructure-setup.md) - Terraform-provisioned VPC, NAT instance, SSM access, compute, security groups.
3. [`docs/02-kubeadm-install.md`](docs/02-kubeadm-install.md) - OS prerequisites, containerd, kubelet/kubeadm/kubectl, `kubeadm init`/`join`.
4. [`docs/03-calico-install.md`](docs/03-calico-install.md) - Calico install and the full networking debug chain.
5. [`docs/04-kubeadm-upgrade.md`](docs/04-kubeadm-upgrade.md) - minor-version upgrade procedure, control-plane-first ordering.

## Status

Cluster is up: 3 nodes, Calico healthy, one minor-version upgrade cycle completed. Next: `NetworkPolicy`, storage, scheduling, remaining upgrade cycles, then a platform layer (Helm, Ingress, Argo CD, monitoring) on top.
