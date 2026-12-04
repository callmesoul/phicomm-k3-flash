# tools/pikpak — 死种救星：PikPak 云端 → K3 → NAS

按 [docs/pikpak-to-nas.md](../../docs/pikpak-to-nas.md) 部署。适用场景：磁力链在公网 BT 上没有做种者（aria2 跑多久都是 `0/0`），但 PikPak 云端有缓存——让云端替你去下，K3 只负责把文件搬进 NAS。

| 文件 | 安装位置 | 说明 |
|---|---|---|
| `pikpak-dl.sh` | `/etc/pikpak-dl.sh` | 手动模式：分享链接/文件名 → 取直链 → 丢给 aria2。支持 `--link` 只解析不下载 |
| `pikpak-queue.sh` | `/etc/pikpak-queue.sh` | 串行队列：云端离线下载 → 取直链 → 只挑最大文件 → aria2 落 NAS → 删云端副本 → 下一个。失败自动重试 3 次 |
| `pikpak-watch.sh` | `/etc/pikpak-watch.sh` | 盯 aria2：某个磁力 10 分钟还拿不到元数据（公网死种）→ 自动转进队列，并把死任务清掉 |
| `pikpak-cgi` | `/www/cgi-bin/pikpak` | 队列管理接口（GET + query string），给页面用 |
| `pikpak-page` | `/www/cgi-bin/pikpak-page` | 输出队列页面并带 `no-store`（绕开 uhttpd 的静态缓存） |
| `queue.html` | `/www/pikpak/index.html` | 队列页面：看当前任务、增删条目、置顶，15 秒自动刷新 |
| `nas-mount.sh` | `/etc/nas-mount.sh` | 挂载 NAS 的参考实现：**64KB 块大小**（避开老内核 CIFS bug）+ **写入探针**探活 |
| `proxy-health.sh` | `/etc/proxy-health.sh` | 每 5 分钟测一次代理，结果写 `/tmp/proxy.status`（队列页显示徽标、队列脚本据此跳过） |

## 安装

```sh
K3=root@192.168.2.1

# 1) 依赖
ssh $K3 "opkg update && opkg install curl jq ca-bundle"     # 源需指向 archive.openwrt.org

# 2) token（PikPak 网页版 DevTools → Local Storage 取 access_token）
ssh $K3 "cat > /etc/pikpak.token && chmod 600 /etc/pikpak.token"   # 粘贴后 Ctrl-D

# 3) 脚本
for f in pikpak-dl.sh pikpak-queue.sh pikpak-watch.sh; do
  cat tools/pikpak/$f | ssh $K3 "cat > /etc/$f"
done
ssh $K3 "chmod +x /etc/pikpak-dl.sh /etc/pikpak-queue.sh /etc/pikpak-watch.sh"

# 4) 队列页
cat tools/pikpak/pikpak-cgi  | ssh $K3 "cat > /www/cgi-bin/pikpak"
cat tools/pikpak/pikpak-page | ssh $K3 "cat > /www/cgi-bin/pikpak-page"
cat tools/pikpak/queue.html  | ssh $K3 "mkdir -p /www/pikpak && cat > /www/pikpak/index.html"
ssh $K3 "chmod +x /www/cgi-bin/pikpak /www/cgi-bin/pikpak-page"

# 5) 状态目录 + cron
ssh $K3 "mkdir -p /etc/pikpak-queue && touch /etc/pikpak-queue/list.txt /etc/pikpak-queue/seen.txt /etc/pikpak-queue/pending.txt"
ssh $K3 "crontab -l | grep -v pikpak | { cat; \
  echo '*/5 * * * * /etc/pikpak-watch.sh >/dev/null 2>&1'; \
  echo '*/10 * * * * /etc/pikpak-queue.sh >/dev/null 2>&1'; } | crontab -"
```

AriaNg 入口：在 `/www/ariang/index.html` 的 `</body>` 前插入

```html
<a href="/cgi-bin/pikpak-page" target="_blank"
   style="position:fixed;right:14px;bottom:14px;z-index:9999;background:#2b3440;color:#dfe5ec;
          border:1px solid #3a4552;border-radius:8px;padding:8px 12px;font:13px sans-serif;
          text-decoration:none">PikPak 队列</a>
```

## 用法

```sh
# 手动：分享链接（需先转存到自己云盘）
/etc/pikpak-dl.sh "https://mypikpak.com/s/xxxx"

# 只取直链
/etc/pikpak-dl.sh --link "https://mypikpak.com/s/xxxx"

# 自动：在 AriaNg 里正常加磁力即可
#   - 有源 → aria2 直接 BT 下载
#   - 10 分钟没元数据 → watch 接管 → 队列 → 云端下 → 落 NAS
```

队列状态文件：`/etc/pikpak-queue/state`（`dl|<云端目录id>|<aria2 gid>` / `cloud|<id>|` / 空=空闲）

## 关键实现细节（改代码前先看）

1. **API 必须走代理**：K3 直连 `api-drive.mypikpak.com` 会被判地区（`Share Unavailable in Your Region`），所有 curl 都带 `-x http://127.0.0.1:7890`
2. **云下载的 url 是嵌套对象**：`{"url":{"url":"magnet:?..."}}`
3. **只取最大文件**：用 `jq max_by(.size)`，**不要用 `sort -rn`**（K3 的 busybox sort 不排序）
4. **免费配额 6GB**：串行 + 下完删云端；创建任务失败时**保留队列条目**重试，不能 `sed -i 1d` 丢掉
5. **CGI 只支持 GET**：uhttpd 不转发非表单 POST 的 body
6. **页面别用 `top` 当函数名**：和 `window.top` 冲突会让整个脚本不执行
7. **NAS 挂载必须用 64KB 块**：`rsize/wsize=1048576` 会让老内核在 `lib/iov_iter.c:979` 报 WARNING 并崩掉挂载，长下载必中断
8. **探活要写入**：`ls`/`cat` 命中缓存，会话死了也返回成功，必须 `echo x > /mnt/nas/.k3health`
9. **删除是否生效看配额**：PikPak 文件列表有缓存，`about.quota.usage` 才是准的
10. **健康检查必须带 `curl -f`**：代理挂了时 xray 会返回 502，不带 `-f` 时 curl 退出码仍是 0，会被误判成"代理正常"
11. **代理挂了要能识别**：队列每轮先做一次代理预检（带 `-f`），不通就跳过本轮、不动队列；否则会刷一堆 "Insufficient cloud storage" 之类的误导性错误

完整坑表见 [docs/pikpak-to-nas.md](../../docs/pikpak-to-nas.md#已实测的坑)。
