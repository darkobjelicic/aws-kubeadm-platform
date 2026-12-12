#!/bin/bash
# This script is used to enable NAT on a Linux system using nftables. 
# It configures the system to forward IPv4 packets and sets up a NAT table with a 
# POSTROUTING chain that masquerades outgoing traffic on the eth0 interface. 
# The script also enables and starts the nftables service to apply the configuration.
set -euxo pipefail

echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-nat.conf
sysctl --system

dnf install -y nftables

# AWS Nitro instances use predictable network interface naming (ensX/enaX),
# not the traditional eth0 - detect the actual primary interface instead of
# hardcoding a name that may not exist.
PRIMARY_IFACE=$(ip -o -4 route show to default | awk '{print $5}')

cat <<EOF >> /etc/sysconfig/nftables.conf
table ip nat {
    chain POSTROUTING{
        type nat hook postrouting priority 100;
        oifname "$PRIMARY_IFACE" masquerade
    }
}
EOF

systemctl enable --now nftables
