#!/bin/sh
# pikpak-watch.sh — 盯 aria2，把"公网没源的磁力"自动转给 PikPak 云端
#
# 判据: 任务有 infoHash、totalLength 仍为 0（拿不到元数据）、且已观察 >= 600 秒
# 动作: 拼出 magnet -> 写进 /etc/pikpak-queue/list.txt -> 从 aria2 移除该死任务
#       （之后由 pikpak-queue.sh 负责云端下载 -> 传 NAS）
CFG=/etc/pikpak-queue
LIST=$CFG/list.txt
SEEN=$CFG/seen.txt     # 已接管的 infohash
PEND=$CFG/pending.txt  # infohash|首次看到的时间戳|gid
RPC=http://127.0.0.1:6800/jsonrpc
RPC_SECRET=$(sed -n 's/^rpc-secret=//p' /etc/aria2/aria2.conf)
AGE=600

mkdir -p "$CFG"; touch "$LIST" "$SEEN" "$PEND"
log() { logger -t pikpak-watch "$*"; }
aria() { curl -sS --max-time 20 "$RPC" -H "Content-Type: application/json" --data-binary "$1"; }
now=$(date +%s)

# 收集候选：active + waiting
GIDS=$(aria '{"jsonrpc":"2.0","id":"a","method":"aria2.tellActive","params":["token:'"$RPC_SECRET"'"]}' | jq -r '.result[].gid')
GIDS="$GIDS $(aria '{"jsonrpc":"2.0","id":"w","method":"aria2.tellWaiting","params":["token:'"$RPC_SECRET"'",0,100]}' | jq -r '.result[].gid')"

for g in $GIDS; do
	[ -n "$g" ] || continue
	info=$(aria '{"jsonrpc":"2.0","id":"s","method":"aria2.tellStatus","params":["token:'"$RPC_SECRET"'","'"$g"'",["infoHash","totalLength","files"]]}')
	h=$(echo "$info" | jq -r '.result.infoHash // empty')
	tl=$(echo "$info" | jq -r '.result.totalLength // "0"')
	[ -n "$h" ] || continue
	[ "$h" = "null" ] && continue
	[ "${#h}" -eq 40 ] || continue
	[ "$tl" = "0" ] || continue
	grep -qx "$h" "$SEEN" && continue

	line=$(grep "^$h|" "$PEND" 2>/dev/null | head -1)
	if [ -z "$line" ]; then
		echo "$h|$now|$g" >> "$PEND"
		continue
	fi
	t0=$(echo "$line" | cut -d'|' -f2)
	[ $((now - t0)) -ge $AGE ] || continue

	name=$(echo "$info" | jq -r '.result.files[0].path // ""' | sed "s/^\[METADATA\]//")
	[ -n "$name" ] || name="$h"
	[ -s "$LIST" ] && [ -n "$(tail -c1 "$LIST")" ] && echo >> "$LIST"
	echo "$name|magnet:?xt=urn:btih:$h&dn=$name" >> "$LIST"
	echo "$h" >> "$SEEN"
	aria '{"jsonrpc":"2.0","id":"r","method":"aria2.forceRemove","params":["token:'"$RPC_SECRET"'","'"$g"'"]}' >/dev/null
	log "接管 $name ($h)，已移出 aria2"
	sed -i "/^$h|/d" "$PEND"
done

# 清理已消失任务的 pending 记录（任务被用户手动删掉的情况）
tmp="$PEND.tmp"; : > "$tmp"
while IFS='|' read -r h t g; do
	[ -n "$h" ] || continue
	aria '{"jsonrpc":"2.0","id":"c","method":"aria2.tellStatus","params":["token:'"$RPC_SECRET"'","'"$g"'",["status"]]}' | grep -q '"result"' && echo "$h|$t|$g" >> "$tmp"
done < "$PEND"
mv "$tmp" "$PEND"