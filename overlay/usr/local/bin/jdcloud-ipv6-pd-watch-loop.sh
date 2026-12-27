#!/bin/sh
# Trigger the IPv6 PD deprecation check immediately on br-lan address changes.
# The systemd timer remains as a slow fallback.
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

stdbuf -oL ip monitor address dev br-lan 2>/dev/null | while IFS= read -r line; do
    # Give networkd a moment to finish the remove/add sequence, then check once.
    sleep 0.5
    /usr/bin/perl /usr/local/bin/jdcloud-ipv6-pd-deprecate.pl
done
