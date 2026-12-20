# kubeadm Minor Version Upgrade

Procedure for upgrading one minor version at a time (e.g. 1.35 → 1.36). kubeadm does not support skipping minor versions - each one must be applied in sequence.

**Macro order: control plane first, then workers, one at a time.** kubelet must never run a newer minor than the `kube-apiserver` it talks to - only older, within the supported skew. Upgrading a worker's kubelet before the control plane's `kube-apiserver` puts the kubelet ahead of the API server, which violates that invariant. It may not fail visibly on a single-minor jump, but it's an unsupported state and risks breaking on API fields the older `kube-apiserver` doesn't know about.

## 1. Control plane node

### 1.1 Point the apt repo at the new minor

The repo URL encodes the minor version (see `02-kubeadm-install.md` §3). Edit the existing repo file in place - the signing key already in `/etc/apt/keyrings/kubernetes-apt-keyring.gpg` is valid for every minor's repo, no need to re-fetch it:

```bash
sudo sed -i 's#/v1\.35/#/v1.36/#' /etc/apt/sources.list.d/kubernetes.list
sudo apt-get update
```

Check what's actually available before picking a target patch version:

```bash
sudo apt-cache madison kubeadm
```

### 1.2 Upgrade kubeadm

Pin the exact patch version from the `madison` output - leaving the version unpinned installs the newest available, which is usually fine but not guaranteed to match across nodes if run at different times:

```bash
sudo apt-mark unhold kubeadm && \
sudo apt-get update && sudo apt-get install -y kubeadm='1.36.8-*' && \
sudo apt-mark hold kubeadm

kubeadm version
```

### 1.3 Plan and apply

```bash
sudo kubeadm upgrade plan
sudo kubeadm upgrade apply v1.36.8
```

`kubeadm upgrade plan` checks the globally latest stable release, not just the next minor. If that's more than one minor ahead of the locally installed kubeadm binary, it logs `remote version is much newer: vX.Y.Z; falling back to: stable-1.36` and plans against the latest patch of the installed kubeadm's own minor instead - a built-in guard against accidentally planning a multi-minor jump.

`upgrade apply` **must** run as root - a bare `kubeadm upgrade apply` (no `sudo`) fails with `permission denied` reading `/etc/kubernetes/admin.conf`. It rewrites the static pod manifests for etcd, kube-apiserver, kube-controller-manager, and kube-scheduler one at a time; kubelet detects each manifest change and restarts that component. Transient `"Unexpected error when reading response body" err="context deadline exceeded"` lines while etcd restarts are expected noise from the client retrying against a momentarily-unavailable API server, not a failure - wait for the `Component "X" upgraded successfully!` lines and the final `SUCCESS!`.

### 1.4 Drain, upgrade kubelet/kubectl, uncordon

```bash
kubectl drain <control-plane-node> --ignore-daemonsets
```

DaemonSet pods (`calico-node`, `csi-node-driver`, `kube-proxy`) are left in place as the flag intends. Regular Deployments that tolerate the control-plane taint (`coredns`, `calico-apiserver`, `tigera-operator`) **do** get evicted and rescheduled elsewhere - expected, not a sign anything is wrong.

```bash
sudo apt-mark unhold kubelet kubectl && \
sudo apt-get update && sudo apt-get install -y kubelet='1.36.8-*' kubectl='1.36.8-*' && \
sudo apt-mark hold kubelet kubectl

sudo systemctl daemon-reload
sudo systemctl restart kubelet

kubectl uncordon <control-plane-node>
```

## 2. Each worker, one at a time

### 2.1 Repo + kubeadm (and optionally kubectl, it's just a client binary so timing doesn't matter functionally)

Repeat §1.1, then:

```bash
sudo apt-mark unhold kubeadm kubectl && \
sudo apt-get update && sudo apt-get install -y kubeadm='1.36.8-*' kubectl='1.36.8-*' && \
sudo apt-mark hold kubeadm kubectl
```

### 2.2 Drain - from the control plane, not the worker

```bash
kubectl drain <worker-node> --ignore-daemonsets --delete-emptydir-data
```

A worker never gets a kubeconfig (`02-kubeadm-install.md` only sets one up on the control plane), so running `kubectl` on the worker itself fails: `The connection to the server localhost:8080 was refused`. Drain and uncordon always run from the control plane (or anywhere else with a working kubeconfig), targeting the worker by node name.

### 2.3 `kubeadm upgrade node` - on the worker, after draining

```bash
sudo kubeadm upgrade node
```

Drain must happen **before** this command, not after - draining after `kubeadm upgrade node` still cordons/evicts correctly, but it's out of the documented order and not something to rely on. Output confirms this only touches the kubelet config on a non-control-plane node: `Skipping prepull. Not a control plane node.` / `Skipping phase. Not a control plane node.` for every control-plane-only phase.

### 2.4 Upgrade kubelet, restart, uncordon

```bash
sudo apt-mark unhold kubelet && \
sudo apt-get update && sudo apt-get install -y kubelet='1.36.8-*' && \
sudo apt-mark hold kubelet

sudo systemctl daemon-reload
sudo systemctl restart kubelet
```

From the control plane:

```bash
kubectl uncordon <worker-node>
```

Do not start the next worker until the previous one shows `Ready` again.

## 3. Verification

```bash
kubectl get nodes
kubectl get pods -n kube-system -o wide
kubeadm version
kubectl version --client
```

All nodes should report the new version with no `SchedulingDisabled` suffix (confirms every drained node was uncordoned). `etcd`/`kube-apiserver`/`kube-controller-manager`/`kube-scheduler` pods should show a recent restart timestamp, confirming the static pod manifests actually changed - a node reporting the new kubelet version doesn't by itself prove the control plane components were upgraded.
