#!/bin/sh
# 代理健康检查：结果写 /tmp/proxy.status，供队列脚本和页面读取
# 注意 -f：没有它，代理返回 502 时 curl 退出码仍是 0，会被误判成"正常"
OUT=/tmp/proxy.status
if curl -fsS -x http://127.0.0.1:7890 --max-time 8 -o /dev/null \
	"http://www.gstatic.com/generate_204" 2>/dev/null; then
	echo "ok $(date +%s)" > "$OUT"
else
	echo "fail $(date +%s)" > "$OUT"
fi
