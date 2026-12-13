#!/bin/sh
# Boot from a bench AMI made by `bench.sh image`. The bootstrap already ran when the AMI was built,
# so this only re-applies the FreeBSD DNS fix (DHCP can leave /etc/resolv.conf empty) and marks the box ready.
set -eu
if [ "$(uname -s)" = FreeBSD ] && ! grep -q '^nameserver' /etc/resolv.conf; then
  printf 'nameserver 169.254.169.253\n' > /etc/resolv.conf
fi
echo "baked AMI: bootstrap not run on this boot" > /var/log/bench-ready
