# kubeadm Cluster Bootstrap

Manual bring-up of a 3-node cluster (1 control plane + 2 workers) on Ubuntu 24.04 ARM64 EC2 instances, private subnet, SSM Session Manager access only (no SSH, no public IP).

- Kubernetes version: pinned to the exact minor via the apt repo URL (see §3). Pinning lets `kubeadm upgrade` be exercised deliberately later instead of drifting via `apt-get upgrade`.
- Pod network CIDR: `192.168.0.0/16`. Chosen to not collide with the VPC CIDR (`172.16.0.0/16`).

All steps run identically on all 3 nodes unless noted otherwise. Run as root (`sudo -i`) or prefix each command with `sudo`.

## 1. OS prerequisites

### 1.1 Disable swap

```bash
sudo swapoff -a
sudo sed -i '/\sswap\s/ s/^\(.*\)$/#\1/' /etc/fstab
```

kubelet refuses to start reliably with swap enabled - memory limits and eviction logic assume all accounted memory is real RAM, not swapped.

### 1.2 Kernel modules and sysctl

```bash
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF

sudo modprobe overlay
sudo modprobe br_netfilter

cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF

sudo sysctl --system
```

- `overlay` - containerd uses the overlay filesystem for image layers.
- `br_netfilter` - without it, traffic crossing the Linux bridge (how the CNI connects same-node pods) bypasses iptables, which means it bypasses Service and NetworkPolicy enforcement as well.
- `net.ipv4.ip_forward=1` - the node must forward packets between pods and from pods to the outside.

**Note:** if the up-arrow in an SSM session prints `^[[A` instead of recalling history, the default SSM shell lacks a real readline. Run `bash` right after connecting.

## 2. containerd

Installed from Docker's apt repo (`containerd.io` package), not Ubuntu's default repo.

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg

sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
sudo chmod a+r /etc/apt/keyrings/docker.gpg

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
  sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

sudo apt-get update
sudo apt-get install -y containerd.io

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

sudo systemctl restart containerd
sudo systemctl enable containerd
```

`containerd config default` generates `SystemdCgroup = false` (the `cgroupfs` driver). kubelet (1.22+) expects the `systemd` driver. A mismatch does not fail immediately but causes instability under load - two cgroup hierarchies end up fighting over the same resources.

**Note:** backslash-continued or long single-line commands with nested `$(...)` occasionally get mangled when pasted into an SSM session. Retry, or split into smaller commands.

## 3. kubelet / kubeadm / kubectl

Official `pkgs.k8s.io` repo (`apt.kubernetes.io` is deprecated/dead). The repo URL encodes the exact minor version.

```bash
sudo apt-get update
sudo apt-get install -y apt-transport-https ca-certificates curl gpg

curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.35/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg

echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.35/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list

sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl
```

`apt-mark hold` prevents `apt-get upgrade` from silently pulling a newer minor. Version changes only happen deliberately, through `kubeadm upgrade` (see `04-kubeadm-upgrade.md`) - kubeadm does not support skipping minor versions.

**Expected state:** `kubelet` is enabled but stays `inactive (dead)` until `kubeadm init`/`join` - the package ships a `ConditionPathExists` guard on a config file that doesn't exist yet. Not a failure.

## 4. `kubeadm init` (control plane only)

```bash
sudo kubeadm init --pod-network-cidr=192.168.0.0/16 --apiserver-advertise-address=<control-plane-private-ip>
```

`--apiserver-advertise-address` is required here because the node has no public IP and kubeadm cannot otherwise reliably pick the right interface.

Takes one to two minutes (image pulls, certificate generation, static pod manifests for etcd/apiserver/controller-manager/scheduler). The output ends with a `kubeadm join` command containing a token (24h TTL) and a `--discovery-token-ca-cert-hash` - save the full block for §5.

Set up kubeconfig for the regular user:

```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
```

## 5. Joining workers

On **each** worker, as root (`sudo su` / `sudo -i` - `kubeadm join`'s preflight checks the effective UID directly, a bare `sudo` prefix on the join command itself is not equivalent):

```bash
kubeadm join <control-plane-ip>:6443 --token <token> \
    --discovery-token-ca-cert-hash sha256:<hash>
```

Verify from the control plane:

```bash
kubectl get nodes -o wide
```

All 3 nodes appear, but `NotReady` - expected, no CNI is installed yet, so there is no pod network and kubelet cannot report Ready. See `03-calico-install.md`.
