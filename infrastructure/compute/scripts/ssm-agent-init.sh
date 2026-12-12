#!/bin/bash
set -euxo pipefail

if snap list amazon-ssm-agent >/dev/null 2>&1; then
  snap remove amazon-ssm-agent
fi

rm -rf /var/lib/amazon/ssm/registration

mkdir -p /tmp/ssm
cd /tmp/ssm
wget --timeout=15 --tries=3 https://s3.eu-central-1.amazonaws.com/amazon-ssm-eu-central-1/latest/debian_arm64/amazon-ssm-agent.deb
dpkg -i amazon-ssm-agent.deb

systemctl enable --now amazon-ssm-agent
