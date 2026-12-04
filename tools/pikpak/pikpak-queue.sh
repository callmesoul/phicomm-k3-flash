#!/bin/sh
# pikpak-queue.sh — 串行处理 PikPak 队列
# 流程: 取一个磁力 -> PikPak 云端离线下载 -> 等完成 -> 传直链给 aria2 落 NAS
#       -> 等 aria2 完成 -> 删掉云端的副本腾空间 -> 下一个
# 由 cron 每 10 分钟驱动；同一时刻只跑一个任务（受免费空间 6GB 限制）
CFG=/etc/pikpak-queue
LIST=$CFG/list.txt
STATE=$CFG/state
API=https://api-drive.mypikpak.com
TOK=$(cat /etc/pikpak.token)
RPC=http://127.0.0.1:6800/jsonrpc
RPC_SECRET=$(sed -n 's/^rpc-secret=//p' /etc/aria2/aria2.conf)
DEST=/mnt/nas/AV

mkdir -p "$CFG"
[ -f "$STATE" ] || : > "$STATE"

log() { logger -t pikpak-queue "$*"; }
api() { curl -sS --max-time 45 -x http://127.0.0.1:7890 -H "Authorization: Bearer $TOK" \
	-H "X-Client-ID: YUMx5nI8ZU8Ap8pm" -H "X-Device-ID: 7b3a1e5c9f2d4a8b" "$@"; }
aria() { curl -sS --max-time 20 "$RPC" -H "Content-Type: application/json" --data-binary "$1"; }

phase=$(cut -d'|' -f1 "$STATE" 2>/dev/null)
cid=$(cut -d'|' -f2 "$STATE" 2>/dev/null)
gid=$(cut -d'|' -f3 "$STATE" 2>/dev/null)

case "$phase" in
dl)
	st=$(aria '{"jsonrpc":"2.0","id":"x","method":"aria2.tellStatus","params":["token:'"$RPC_SECRET"'","'"$gid"'",["status"]]}' | jq -r '.result.status // "none"')
	case "$st" in
	complete)
		# 兜底：文件若落在 AV 根目录，挪进同名子目录
		fpath=$(aria '{"jsonrpc":"2.0","id":"p","method":"aria2.tellStatus","params":["token:'"$RPC_SECRET"'","'"$gid"'",["files"]]}' | jq -r '.result.files[0].path // empty')
		if [ -n "$fpath" ] && [ "$(dirname "$fpath")" = "$DEST" ]; then
			b=$(basename "$fpath")
			base=$(printf '%s' "$b" | sed 's/\.[^.]*$//; s/\[[^]]*\]//g; s/^[a-zA-Z0-9.-]*\.com@//g')
			mkdir -p "$DEST/$base" && mv -f "$fpath" "$DEST/$base/$b" && log "已归位: $base/$b"
		fi
		api -X DELETE "$API/drive/v1/files/$cid?permanent=true" >/dev/null 2>&1
		rm -f "$CFG/retry.$cid"
		log "完成，已删除云端副本 $cid"
		: > "$STATE" ;;
	error|none)
		# NAS 挂载抖动会让 aria2 写盘失败 —— 自动重试，最多 3 次
		rcf="$CFG/retry.$cid"
		n=$(cat "$rcf" 2>/dev/null)
		[ -n "$n" ] || n=0
		n=$((n + 1))
		if [ "$n" -le 10 ]; then
			echo "$n" > "$rcf"
			echo "cloud|$cid|" > "$STATE"
			log "aria2 失败($st)，第 $n 次重试（下一轮重新取直链）"
		else
			rm -f "$rcf"
			echo "$(date '+%F %T') $cid $st" >> "$CFG/failed.txt"
			log "aria2 失败($st)，已重试 10 次，记入 failed.txt 跳过"
			: > "$STATE"
		fi ;;
	esac ;;
cloud)
	f=$(api "$API/drive/v1/files/$cid")
	ph=$(echo "$f" | jq -r '.phase // empty')
	case "$ph" in
	PHASE_TYPE_COMPLETE)
		kind=$(echo "$f" | jq -r '.kind')
		if [ "$kind" = "drive#folder" ]; then
			fid=$(api "$API/drive/v1/files?parent_id=$cid&limit=200" |
				jq -r '[.files[] | select(.kind=="drive#file")] | max_by(.size|tonumber) | .id')
		else
			fid=$cid
		fi
		# 只保留正片：删掉同目录里的其它文件（广告/样片），立刻释放云端配额
		api "$API/drive/v1/files?parent_id=$cid&limit=200" |
			jq -r --arg keep "$fid" '.files[] | select(.kind=="drive#file" and .id!=$keep) | .id' |
			while read -r junk; do
				[ -n "$junk" ] && api -X DELETE "$API/drive/v1/files/$junk?permanent=true" >/dev/null 2>&1
			done
		meta=$(api "$API/drive/v1/files/$fid")
		link=$(echo "$meta" | jq -r '.web_content_link // empty')
		name=$(echo "$meta" | jq -r '.name // "pikpak-file"')
		if [ -n "$link" ]; then
			# 按番号建子目录：AV/<番号>/<番号>.mp4（和现有库结构一致）
			base=$(printf '%s' "$name" | sed 's/\.[^.]*$//; s/\[[^]]*\]//g; s/^[a-zA-Z0-9.-]*\.com@//g; s/^[[:space:]]*//; s/[[:space:]]*$//')
			[ -n "$base" ] || base="$cid"
			mkdir -p "$DEST/$base"
			fname=$(printf '%s' "$name" | sed 's/\[[^]]*\]//g; s/^[a-zA-Z0-9.-]*\.com@//g')
			[ -n "$fname" ] || fname="$name"
			body=$(jq -nc --arg s "token:$RPC_SECRET" --arg u "$link" --arg d "$DEST/$base" --arg o "$fname" \
				'{jsonrpc:"2.0",id:"q",method:"aria2.addUri",params:[$s,[$u],{dir:$d,out:$o,"user-agent":"Mozilla/5.0 Chrome/126.0",split:"8","max-connection-per-server":"8","min-split-size":"4M"}]}')
			ng=$(aria "$body" | jq -r '.result // empty')
			if [ -n "$ng" ]; then
				echo "dl|$cid|$ng" > "$STATE"
				log "开始下载 $name (gid=$ng)"
			else
				log "提交 aria2 失败"; : > "$STATE"
			fi
		else
			log "取直链失败 $fid"; : > "$STATE"
		fi ;;
	PHASE_TYPE_ERROR)
		log "云端失败: $(echo "$f" | jq -r '.message // "?"') ($(echo "$f" | jq -r '.name // "?"'))"
		: > "$STATE" ;;
	*)	;; # 还在跑，等下一轮
	esac ;;
*)
	line=$(head -1 "$LIST" 2>/dev/null)
	[ -n "$line" ] || exit 0
	name=$(echo "$line" | cut -d'|' -f1)
	mag=$(echo "$line" | cut -d'|' -f2-)
	# 代理不通时不要建任务：API 全部会失败，还会刷一堆误导性错误
	if ! curl -fsS -x http://127.0.0.1:7890 --max-time 8 -o /dev/null \
		"http://www.gstatic.com/generate_204" 2>/dev/null; then
		log "代理不可用，本轮跳过（检查机场订阅/节点）"
		exit 0
	fi
	# 历史任务若因空间不足失败过，说明这个文件超出免费账号配额，直接跳过，
	# 否则每轮都会新建一个必然失败的任务，把 5 个槽位耗光。
	sz=$(api "$API/drive/v1/tasks?limit=50" |
		jq -r --arg n "$name" '[.tasks[]? | select(.name==$n and .phase=="PHASE_TYPE_ERROR" and ((.message // "") | ascii_downcase | contains("space")))] | first | .file_size // empty')
	if [ -n "$sz" ] && [ "$sz" != "null" ]; then
		echo "$(date '+%F %T') $name $sz" >> "$CFG/skipped.txt"
		sed -i '1d' "$LIST"
		log "跳过 $name：文件 $((sz / 1048576))MB 超出免费配额（6GB）"
		exit 0
	fi

	# 云端若已存在同名任务（上次状态丢失、或已建过），直接认领，
	# 不要重复建任务——重复建会白占配额并卡住整条队列。
	existing=$(api "$API/drive/v1/files?limit=100" |
		jq -r --arg n "$name" '.files[] | select(.kind=="drive#folder" and .name==$n) | .id' | head -1)
	if [ -n "$existing" ]; then
		echo "cloud|$existing|" > "$STATE"
		sed -i '1d' "$LIST"
		log "认领已存在的云端任务: $name ($existing)"
		exit 0
	fi

	resp=$(api -X POST "$API/drive/v1/files" -H "Content-Type: application/json" \
		--data-binary "$(jq -nc --arg n "$name" --arg u "$mag" '{kind:"drive#file",name:$n,upload_type:"UPLOAD_TYPE_URL",url:{url:$u},parent_id:"",folder_type:""}')")
	tid=$(echo "$resp" | jq -r '.file.id // empty')
	tsz=$(echo "$resp" | jq -r '.task.file_size // empty')
	if [ -n "$tsz" ] && [ "$tsz" != "null" ] && [ "$tsz" -gt 5800000000 ] 2>/dev/null; then
		echo "$(date '+%F %T') $name $tsz" >> "$CFG/skipped.txt"
		sed -i '1d' "$LIST"
		bf=$(echo "$resp" | jq -r '.task.file_id // empty')
		[ -n "$bf" ] && api -X DELETE "$API/drive/v1/files/$bf?permanent=true" >/dev/null 2>&1
		log "跳过 $name：$((tsz / 1048576))MB 超出免费配额（6GB），已删云端任务"
		exit 0
	fi

	# 有些响应只给 task_id，不给 file.id —— 回查一次根目录拿到真正的文件夹 id
	if [ -z "$tid" ]; then
		i=0
		while [ $i -lt 5 ]; do
			i=$((i + 1))
			sleep 3
			tid=$(api "$API/drive/v1/files?limit=100" |
				jq -r --arg n "$name" '.files[] | select(.kind=="drive#folder" and .name==$n) | .id' | head -1)
			[ -n "$tid" ] && break
		done
	fi
	if [ -n "$tid" ]; then
		echo "cloud|$tid|" > "$STATE"
		sed -i '1d' "$LIST"
		log "云端任务已创建: $name ($tid)"
	else
		errmsg=$(echo "$resp" | jq -r '.error_description // .error // "?"')
		case "$errmsg" in
		*[Ss]torage*|*space*)
			# 有些种子大到 PikPak 直接拒绝建任务，连 file_size 都拿不到；
			# 连续 3 次都是空间不足就认定它超配额，跳过，别把队列堵死。
			af="$CFG/attempt.$(printf '%s' "$name" | tr -c 'a-zA-Z0-9.-' '_')"
			n=$(cat "$af" 2>/dev/null); [ -n "$n" ] || n=0
			n=$((n + 1))
			echo "$n" > "$af"
			if [ "$n" -ge 3 ]; then
				echo "$(date '+%F %T') $name unknown(space-error x$n)" >> "$CFG/skipped.txt"
				sed -i '1d' "$LIST"
				rm -f "$af"
				log "跳过 $name：连续 $n 次空间不足（文件超出 6GB 配额）"
			else
				log "创建云任务失败（第 $n/3 次，稍后重试）: $errmsg"
			fi ;;
		*)
			log "创建云任务失败（保留在队首，稍后重试）: $errmsg" ;;
		esac
	fi ;;
esac