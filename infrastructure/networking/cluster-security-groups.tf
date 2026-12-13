resource "aws_security_group" "control_plane" {
  name        = "kubeadm-platform-control-plane"
  description = "Security group for the kubeadm control plane node"
  vpc_id      = aws_vpc.cluster.id

  tags = {
    Name = "kubeadm-platform-control-plane"
  }
}

resource "aws_security_group" "worker" {
  name        = "kubeadm-platform-worker"
  description = "Security group for kubeadm worker nodes"
  vpc_id      = aws_vpc.cluster.id

  tags = {
    Name = "kubeadm-platform-worker"
  }
}

resource "aws_vpc_security_group_ingress_rule" "control_plane_from_worker" {
  security_group_id            = aws_security_group.control_plane.id
  referenced_security_group_id = aws_security_group.worker.id
  ip_protocol                  = "-1"
  description                  = "Allow all traffic from workers (cluster nodes fully trust each other: kube-apiserver, kubelet, and CNI control/data plane all need arbitrary ports)"
}

resource "aws_vpc_security_group_ingress_rule" "control_plane_from_self" {
  security_group_id            = aws_security_group.control_plane.id
  referenced_security_group_id = aws_security_group.control_plane.id
  ip_protocol                  = "-1"
  description                  = "Allow all traffic between control plane nodes (future HA, same trust rationale as control_plane_from_worker)"
}

resource "aws_vpc_security_group_ingress_rule" "worker_from_control_plane" {
  security_group_id            = aws_security_group.worker.id
  referenced_security_group_id = aws_security_group.control_plane.id
  ip_protocol                  = "-1"
  description                  = "Allow all traffic from control plane (see control_plane_from_worker)"
}

resource "aws_vpc_security_group_ingress_rule" "worker_from_self" {
  security_group_id            = aws_security_group.worker.id
  referenced_security_group_id = aws_security_group.worker.id
  ip_protocol                  = "-1"
  description                  = "Allow all traffic between worker nodes (see control_plane_from_worker)"
}

resource "aws_vpc_security_group_egress_rule" "control_plane_all" {
  security_group_id = aws_security_group.control_plane.id
  # See worker_all below for the same justification.
  # trivy:ignore:AWS-0104
  cidr_ipv4   = "0.0.0.0/0"
  ip_protocol = "-1"
  description = "Allow all outbound traffic"
}

resource "aws_vpc_security_group_egress_rule" "worker_all" {
  security_group_id = aws_security_group.worker.id
  # Nodes need broad outbound access for package updates, container registry
  # pulls (CDN-backed, non-enumerable IP ranges), and SSM. Meaningful restriction
  # would require VPC endpoints / an egress filtering proxy, disproportionate for
  # this lab. All egress funnels through a single NAT instance.
  # trivy:ignore:AWS-0104
  cidr_ipv4   = "0.0.0.0/0"
  ip_protocol = "-1"
  description = "Allow all outbound traffic"
}

resource "aws_security_group" "nat" {
  name        = "kubeadm-platform-nat"
  description = "Security group for the NAT instance"
  vpc_id      = aws_vpc.cluster.id

  tags = {
    Name = "kubeadm-platform-nat"
  }
}

resource "aws_vpc_security_group_ingress_rule" "nat_from_control_plane" {
  security_group_id            = aws_security_group.nat.id
  referenced_security_group_id = aws_security_group.control_plane.id
  ip_protocol                  = "-1"
  description                  = "Allow all traffic from control plane needing internet egress"
}

resource "aws_vpc_security_group_ingress_rule" "nat_from_worker" {
  security_group_id            = aws_security_group.nat.id
  referenced_security_group_id = aws_security_group.worker.id
  ip_protocol                  = "-1"
  description                  = "Allow all traffic from workers needing internet egress"
}

resource "aws_vpc_security_group_egress_rule" "nat_all" {
  security_group_id = aws_security_group.nat.id
  # NAT instance must reach arbitrary internet destinations on behalf of
  # private-subnet nodes (registries, package repos, SSM). This is its entire
  # purpose; restricting it would break the nodes it exists to serve.
  # trivy:ignore:AWS-0104
  cidr_ipv4   = "0.0.0.0/0"
  ip_protocol = "-1"
  description = "Allow all outbound traffic to the internet"
}