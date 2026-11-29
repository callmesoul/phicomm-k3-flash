#!/bin/sh
# Manually pick the sing-box exit node through the Clash API (no restart).
#
#   select-node.sh            # show the current node
#   select-node.sh singapore  # switch to anytls-singapore
#
# Note: the auto-node.sh cron may override this on its next run.

API_PORT=9090
SOCKS_HTTP="http://127.0.0.1:7890"   # xray http inbound, for the exit check
TARGET="$1"

show_current() {
	printf 'GET /proxies/auto HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n' |
		nc 127.0.0.1 "$API_PORT" 2>/dev/null |
		sed -n 's/.*"now": *"\([a-z0-9-]*\)".*/\1/p' | head -1
}

if [ -z "$TARGET" ]; then
	echo "current: $(show_current)"
	exit 0
fi

name="anytls-$TARGET"
body="{\"name\":\"$name\"}"
len=$(printf %s "$body" | wc -c)

resp=$(printf 'PUT /proxies/auto HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
	"$len" "$body" | nc 127.0.0.1 "$API_PORT" 2>/dev/null | head -1)

case "$resp" in
*204*) echo "switched to $name" ;;
*)     echo "switch failed: $resp"; exit 1 ;;
esac

sleep 1
echo "exit check:"
http_proxy="$SOCKS_HTTP" wget -q -O - -T 15 http://ip-api.com/line/?fields=country,isp 2>/dev/null
