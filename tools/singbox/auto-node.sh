#!/bin/sh
# K3 auto node selector: every run, latency-screen all AnyTLS nodes, throughput-test
# the top few, then switch the sing-box "auto" selector via Clash API (no restart).
# Installed at /etc/k3-auto-node.sh, driven by crontab (*/15 * * * *).

TAG="auto-node"
API="127.0.0.1:9090"
GEO_URL="http://ip-api.com/line/?fields=country"
SPEED_URL="http://cachefly.cachefly.net/1mb.test"
MIN_KBPS=80
KEEP_RATIO=75
COOLDOWN=2700

# name:test_port
NODES="japan:17901 japan2:17902 singapore:17903 singapore2:17904 hongkong:17905 hongkong2:17906 taiwan:17907 us-la:17908 india:17909"

now() { cut -d' ' -f1 /proc/uptime; }

elapsed_ms() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%d",(b-a)*1000}'; }

port_of() {
	for n in $NODES; do
		[ "${n%%:*}" = "$1" ] && { echo "${n##*:}"; return 0; }
	done
	return 1
}

api_get_current() {
	printf 'GET /proxies/auto HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n' |
		nc 127.0.0.1 9090 2>/dev/null |
		sed -n 's/.*"now": *"\([a-z0-9-]*\)".*/\1/p' | head -1
}

api_switch() {
	body="{\"name\":\"$1\"}"
	len=$(printf %s "$body" | wc -c)
	printf 'PUT /proxies/auto HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
		"$len" "$body" | nc 127.0.0.1 9090 2>/dev/null | head -1 | grep -q "204" && return 0
	return 1
}

latency() {
	t0=$(now)
	http_proxy="http://127.0.0.1:$1" wget -q -O /dev/null -T 6 "$GEO_URL" 2>/dev/null || return 1
	t1=$(now)
	elapsed_ms "$t0" "$t1"
}

throughput() {
	t0=$(now)
	http_proxy="http://127.0.0.1:$1" wget -q -O /dev/null -T 30 "$SPEED_URL" 2>/dev/null || return 1
	t1=$(now)
	awk -v a="$t0" -v b="$t1" 'BEGIN { d = b - a; if (d <= 0.001) d = 0.001; printf "%d", 1024 / d }'
}

# ---- 0. sanity ----
[ -x /usr/bin/sing-box ] || exit 0
netstat -ln 2>/dev/null | grep -q ":9090" || exit 0

current=$(api_get_current)
[ -n "$current" ] || current="vmx-singapore"

# ---- 1. latency screen (cheap, all nodes) ----
: > /tmp/auto-lat.txt
for n in $NODES; do
	name=${n%%:*}
	port=${n##*:}
	l=$(latency "$port") || l=99999
	echo "$l $name" >> /tmp/auto-lat.txt
done

sort -n /tmp/auto-lat.txt 2>/dev/null | head -2 > /tmp/auto-top.txt

# always include the current node, so a fast-but-not-fastest-latency node can win
cur_name=${current#vmx-}
grep -q " $cur_name\$" /tmp/auto-top.txt 2>/dev/null || echo "0 $cur_name" >> /tmp/auto-top.txt

# ---- 2. throughput test on the fastest few + current ----
: > /tmp/auto-tp.txt
while read -r l name; do
	[ -n "$name" ] || continue
	p=$(port_of "$name") || continue
	tp=$(throughput "$p") || tp=0
	echo "$tp $l $name" >> /tmp/auto-tp.txt
done < /tmp/auto-top.txt

# ---- 3. decide ----
best=""
best_tp=0
if [ -s /tmp/auto-tp.txt ]; then
	best=$(sort -rn /tmp/auto-tp.txt | head -1)
	best_tp=${best%% *}
fi

cur_tp=0
[ -s /tmp/auto-tp.txt ] && cur_tp=$(awk -v c="$current" '$3 == c { print $1 }' /tmp/auto-tp.txt | head -1)
[ -n "$cur_tp" ] || cur_tp=0

cur_lat=$(awk -v c="$cur_name" '$2 == c { print $1 }' /tmp/auto-lat.txt 2>/dev/null | head -1)
[ -n "$cur_lat" ] || cur_lat=99999

# a single 1MB sample can time out on a healthy node; give the current node a retry
if [ "$cur_tp" -eq 0 ]; then
	p=$(port_of "$cur_name") && cur_tp=$(throughput "$p" 2>/dev/null)
	[ -n "$cur_tp" ] || cur_tp=0
fi

# current node answers ping but its speed sample keeps failing: no evidence to switch
if [ "$cur_tp" -eq 0 ] && [ "$cur_lat" -lt 9999 ]; then
	logger -t "$TAG" "keep $current (reachable, ${cur_lat}ms, speed sample failed)"
	exit 0
fi

target=""
if [ "$best_tp" -ge "$MIN_KBPS" ]; then
	target=$(echo "$best" | awk '{ print $3 }')
	# keep the current node when it is within KEEP_RATIO% of the best
	if [ "$current" != "vmx-$target" ] && [ "$cur_tp" -gt 0 ] &&
	   [ $((cur_tp * 100)) -ge $((best_tp * KEEP_RATIO)) ]; then
		logger -t "$TAG" "keep $current (${cur_tp}KB/s vs best ${best_tp}KB/s on $target)"
		exit 0
	fi
	# cooldown: 1MB samples are noisy, do not flap on every run
	now_e=$(date +%s)
	last_e=$(cat /tmp/auto-last-switch 2>/dev/null)
	[ -n "$last_e" ] || last_e=0
	if [ "$cur_tp" -gt 0 ] && [ $((now_e - last_e)) -lt $COOLDOWN ]; then
		logger -t "$TAG" "cooldown: keep $current (best ${best_tp}KB/s on $target)"
		exit 0
	fi
else
	# nothing fast enough: fall back to best latency
	target=$(sort -n /tmp/auto-lat.txt | head -1 | awk '{ print $2 }')
	logger -t "$TAG" "throughput low everywhere, using lowest latency: $target"
fi

[ -n "$target" ] || exit 0

if [ "vmx-$target" = "$current" ]; then
	logger -t "$TAG" "still $current (${best_tp}KB/s), nothing to do"
	exit 0
fi

if api_switch "vmx-$target"; then
	date +%s > /tmp/auto-last-switch
	logger -t "$TAG" "switch $current -> vmx-$target (${best_tp}KB/s)"
else
	logger -t "$TAG" "switch to vmx-$target FAILED"
fi
