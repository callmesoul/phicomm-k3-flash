#!/bin/sh
# pikpak-dl.sh — 把 PikPak 分享/云盘里的文件下载到 NAS
#
#   pikpak-dl.sh "https://mypikpak.com/s/<share_id>/..."     # 分享链接
#   pikpak-dl.sh "<文件名或文件夹名>"                          # 按名字在云盘里找
#   pikpak-dl.sh --link "<分享链接>"                          # 只打印直链，不下载
#
# 依赖: curl + jq；token 在 /etc/pikpak.token（600）
# 流程: 分享链接 -> 取标题 -> 在云盘里找到同名的已转存文件夹 -> 取最大视频的直链 -> aria2 落盘
set -e

TOKEN_FILE=/etc/pikpak.token
API=https://api-drive.mypikpak.com
CLIENT_ID=YUMx5nI8ZU8Ap8pm
DEVICE_ID=7b3a1e5c9f2d4a8b
RPC=http://127.0.0.1:6800/jsonrpc
RPC_SECRET=$(sed -n 's/^rpc-secret=//p' /etc/aria2/aria2.conf)
DEST=/mnt/nas/AV

[ -f "$TOKEN_FILE" ] || { echo "缺少 $TOKEN_FILE"; exit 1; }
TOK=$(cat "$TOKEN_FILE")

api() {
	curl -sS --max-time 40 -x http://127.0.0.1:7890 -H "Authorization: Bearer $TOK" \
		-H "X-Client-ID: $CLIENT_ID" -H "X-Device-ID: $DEVICE_ID" "$@"
}

LINK_ONLY=0
[ "$1" = "--link" ] && { LINK_ONLY=1; shift; }
ARG="$1"
[ -n "$ARG" ] || { echo "用法: $0 [--link] <分享链接|文件名>"; exit 1; }

# 1) 分享链接 -> 标题
if echo "$ARG" | grep -q "mypikpak.com/s/"; then
	SID=$(echo "$ARG" | sed -n 's#.*/mypikpak\.com/s/\([^/?]*\).*#\1#p')
	[ -n "$SID" ] || { echo "解析不到 share_id"; exit 1; }
	INFO=$(api "$API/drive/v1/share?share_id=$SID")
	NAME=$(echo "$INFO" | jq -r '.title // empty')
	[ -n "$NAME" ] || { echo "查询分享失败: $INFO"; exit 1; }
else
	NAME="$ARG"
fi
echo "目标: $NAME"

# 2) 在云盘根目录找同名条目
ROOT=$(api "$API/drive/v1/files?limit=200")
ID=$(echo "$ROOT" | jq -r --arg n "$NAME" '.files[] | select(.name==$n) | .id' | head -1)
if [ -z "$ID" ]; then
	ID=$(echo "$ROOT" | jq -r --arg n "$NAME" '.files[] | select(.name|test($n)) | .id' | head -1)
fi
[ -n "$ID" ] || { echo "云盘里没有「$NAME」——需要先在 App/网页里把它转存到自己云盘"; exit 1; }

# 3) 是文件夹就取里面最大的视频，否则就是文件本身
KIND=$(api "$API/drive/v1/files?limit=200" | jq -r --arg i "$ID" '.files[] | select(.id==$i) | .kind')
if [ "$KIND" = "drive#folder" ]; then
	FILE_ID=$(api "$API/drive/v1/files?parent_id=$ID&limit=200" |
		jq -r '[.files[] | select(.kind=="drive#file")] | max_by(.size|tonumber) | .id')
else
	FILE_ID="$ID"
fi
[ -n "$FILE_ID" ] || { echo "没有找到可下载的文件"; exit 1; }

# 3.5) 只保留正片：删掉同目录里的其它文件
if [ -n "$ID" ] && [ "$ID" != "$FILE_ID" ]; then
	api "$API/drive/v1/files?parent_id=$ID&limit=200" |
		jq -r --arg keep "$FILE_ID" '.files[] | select(.kind=="drive#file" and .id!=$keep) | .id' |
		while read -r junk; do
			[ -n "$junk" ] && api -X DELETE "$API/drive/v1/files/$junk?permanent=true" >/dev/null 2>&1
		done
fi

# 4) 取直链
META=$(api "$API/drive/v1/files/$FILE_ID")
LINK=$(echo "$META" | jq -r '.web_content_link // empty')
FNAME=$(echo "$META" | jq -r '.name // "pikpak-download"')
[ -n "$LINK" ] || { echo "取直链失败: $META"; exit 1; }

if [ "$LINK_ONLY" = "1" ]; then
	echo "$LINK"
	exit 0
fi

# 5) 交给 aria2（按番号建子目录）
echo "下载: $FNAME ($(echo "$META" | jq -r '.size'))"
BASE=$(printf '%s' "$FNAME" | sed 's/\.[^.]*$//; s/\[[^]]*\]//g; s/^[[:space:]]*//; s/[[:space:]]*$//')
[ -n "$BASE" ] || BASE="pikpak"
mkdir -p "$DEST/$BASE"
curl -sS --max-time 20 "$RPC" -H "Content-Type: application/json" \
	--data-binary "$(jq -nc --arg s "token:$RPC_SECRET" --arg u "$LINK" --arg d "$DEST/$BASE" --arg o "$FNAME" \
		'{jsonrpc:"2.0",id:"pk",method:"aria2.addUri",params:[$s,[$u],{dir:$d,out:$o,"user-agent":"Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/126.0",split:"8","max-connection-per-server":"8","min-split-size":"4M"}]}')" |
	jq -r 'if .error then "提交失败: \(.error.message)" else "已提交, gid=\(.result)" end'