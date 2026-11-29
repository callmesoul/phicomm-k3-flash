#!/bin/sh
# Keep the Tailscale CGNAT route present.
#
# On this kernel (4.14, OpenWrt 19.07) tailscaled does NOT install the
# 100.64.0.0/10 route by itself -- table 52 only gets 100.100.100.100
# (MagicDNS). Without it, traffic to other tailnet peers falls through to
# the default route and goes out the WAN.
#
# Idempotent: safe to run from rc.local and from cron.

ip link show tailscale0 >/dev/null 2>&1 || exit 0
ip route show | grep -q "^100\.64\.0\.0/10" || ip route add 100.64.0.0/10 dev tailscale0 2>/dev/null

exit 0
