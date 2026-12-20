# Calico CNI - Install and Network Debugging

Calico chosen over Flannel for `NetworkPolicy` support (Flannel has none). Installed via the Tigera Operator.

## 1. First attempt (v3.33.1) - failed

```bash
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/v3_projectcalico_org-v1beta1.yaml
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/tigera-operator.yaml
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/custom-resources.yaml
```

Operator error: `v3 CRD mode requires MutatingAdmissionPolicy support (Kubernetes 1.32+), which this cluster does not serve`. Calico 3.32+ defaults to "native v3 CRDs", which depends on the `MutatingAdmissionPolicy` beta feature gate - not enabled by default on any current release, including 1.35. Fix: use the older, stable aggregated-apiserver architecture instead of enabling a beta gate just for the CNI.

Cleanup, reverse order:

```bash
kubectl delete -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/custom-resources.yaml
kubectl delete -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/tigera-operator.yaml
kubectl delete -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/v3_projectcalico_org-v1beta1.yaml
```

A few `resource mapping not found` errors for `MutatingAdmissionPolicy*` are expected - those resources never existed since the API server never served that group.

## 2. Install v3.29.3

CRDs are bundled in the operator manifest (old pattern, no feature-gate dependency).

```bash
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.29.3/manifests/tigera-operator.yaml
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.29.3/manifests/custom-resources.yaml
```

`custom-resources.yaml` defaults: CIDR `192.168.0.0/16` (matches `kubeadm init --pod-network-cidr`), encapsulation `VXLANCrossSubnet`.

```bash
watch kubectl get tigerastatus
```

## 3. Debug chain - AWS networking, four layers

Discovered in this order; each layer was invisible until the previous one was fixed.

**Layer 1 - BGP (TCP 179).** `calico-node` failed readiness: `BIRD is not ready: BGP not established`. The security group only allowed a narrow set of Kubernetes ports (6443, 2379-2380, 10250, NodePort range) - nothing for Calico's own BGP mesh.

**Layer 2 - VXLAN (UDP 4789) and Typha (TCP 5473).** After opening BGP, `calico-node` on the control plane still couldn't find `bird.cfg` - `confd` generates it, and `confd` couldn't reach Typha (`dial tcp ...:5473: i/o timeout`). Typha runs on the host network (real node IPs), same as BGP.

**Layer 3 - `source_dest_check`.** Even with BGP + VXLAN + Typha open, `ping`/`curl` to a pod IP on another node still lost 100% of packets. `tcpdump` on the destination node, while pinging from the source, showed **nothing arriving** - proof the drop happens at the AWS/hypervisor layer, not in-OS. Root cause: `VXLANCrossSubnet` encapsulation means Calico routes **directly** (no VXLAN wrapper) between nodes on the same VPC subnet, and AWS enables `source_dest_check` on every ENI by default - it silently drops any packet whose source/destination IP isn't the ENI's own registered address (the same mechanism that requires disabling it on a classic NAT instance). Fix: `source_dest_check = false` on both `aws_instance.control_plane` and `aws_instance.worker`. Not a `ForceNew` attribute - modifiable on a running instance via `ModifyInstanceAttribute`, no replacement needed.

**Layer 4 - architecture, not a port.** Even with all three fixes applied, `ping`/`curl` still failed - the security group simply never allowed ICMP or TCP 443 (calico-apiserver) between nodes either. Rather than add a fourth narrow rule, **consolidated** all node-to-node traffic into a single `ip_protocol = "-1"` rule between the `control_plane` and `worker` security groups (plus self-referencing rules for each). Rationale: nodes in the same CNI mesh already fully trust each other by design - the CNI control/data plane needs arbitrary ports, and a compromised node already has overlay-network and BGP-route access regardless of SG granularity. Narrow per-port rules between cluster nodes don't reduce real blast radius, they only guarantee the next unknown CNI port breaks something again. Same pattern already used by the `nat` security group. The cluster-to-outside boundary (NAT egress, future ingress) stays narrow; pod-to-pod restriction inside the cluster is `NetworkPolicy`'s job, not the security group's.

**Diagnostic technique that resolved this:** `tcpdump -i ens5 -n icmp` on the **destination** node while pinging from the source. Nothing captured → dropped at the AWS/hypervisor layer (SG or `source_dest_check`). Captured but no reply → the problem is in-OS (iptables, rp_filter).

## 4. Verifying health

```bash
kubectl get tigerastatus
```
```
NAME        AVAILABLE   PROGRESSING   DEGRADED   SINCE
apiserver   True        False         False      ...
calico      True        False         False      ...
ippools     True        False         False      ...
```

If a `tigerastatus` row stays stuck on a stale (already-fixed) state, the operator doesn't always re-trigger its reconcile loop on its own - force one:

```bash
kubectl delete pod -n tigera-operator -l k8s-app=tigera-operator
```

## 5. Smoke test

```bash
kubectl run nginx-test --image=nginx --restart=Never
kubectl get pods -o wide
curl -s http://<pod-ip> | head -5
```

**DNS: don't use `busybox nslookup` for short names.** `kubectl exec <pod> -- nslookup kubernetes.default` returns `NXDOMAIN` even when DNS is fully healthy - busybox's `nslookup` doesn't correctly apply the `ndots`/`search` suffix chain from `/etc/resolv.conf`. Test with the full FQDN (`kubernetes.default.svc.cluster.local`) or use `dig`/`host`.

**All test pods landing on the same worker?** Expected scheduler behavior, not a bug. Check `kubectl describe node <name> | grep -A5 "Allocated resources"` - the default scheduler (`NodeResourcesFit`) scores by *relatively* free capacity. A worker that already hosts more Calico/system pods looks "fuller" and gets skipped until the other worker catches up.
