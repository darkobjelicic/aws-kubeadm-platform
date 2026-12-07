#!/bin/bash
set -euxo pipefail

if ! snap list amazon-ssm-agent >/dev/null 2>&1; then
  snap install amazon-ssm-agent --classic
fi

systemctl stop snap.amazon-ssm-agent.amazon-ssm-agent.service || true
rm -rf /var/lib/amazon/ssm/registration
systemctl enable --now snap.amazon-ssm-agent.amazon-ssm-agent.service
