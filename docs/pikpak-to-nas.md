# PikPak 云端 → K3 → 家庭 NAS（死种救星）

[javdb](https://javdb.com) 之类的磁力链在公网 BT 上**几乎没有做种者**：aria2 跑一小时也只会显示 `0/0`（连元数据都拿不到），但迅雷/PikPak 却"秒下"——因为那是它们各自的私有网络和离线缓存，不是公共 swarm。

本文记录一条绕过这个问题的流水线：**让 PikPak 云端替你把死种下好，再由 K3 用 aria2 把文件拉回家庭 NAS**。

- 实测环境：斐讯 K3 + OpenWrt 19.07 + aria2 1.35 + PikPak 免费账号
- 部署文件在 [tools/pikpak/](../tools/pikpak/)
- 与 [Xray 透明网关](proxy-transparent-gateway.md) 共存：K3 本地流量不走 TUN，但**调 PikPak API 必须走代理**（见坑 1）

## 架构

```
              ┌──────────── PikPak 云端 ────────────┐
              │  离线下载（它自己去找源/用缓存）      │
              └───────────────┬─────────────────────┘
                              │ 1) 云端下完
                              ▼
   K3 ──(curl, 经 7890 代理)──▶ 取文件直链（web_content_link）
    │
    │ 2) aria2 addUri(直链, dir=/mnt/nas/AV/<番号>/)
    ▼
   /mnt/nas ──SMB──▶ 华为家庭存储（Stash 库）
    │
    │ 3) 下完删云端副本，腾出配额给下一个
    ▼
```

为什么绕这一圈：**K3 没有能直连死种的网络，但能直连 PikPak 的 CDN**。让有源的云替你去取，K3 只负责搬运。

## 前置条件

| 项 | 说明 |
|---|---|
| PikPak 账号 | 免费号即可（6GB 配额、限速 ~300-500KB/s）；需要登录后拿 **access token** |
| K3 依赖 | `curl`、`jq`（`opkg install curl jq ca-bundle`（19.07 的官方源已 EOL，把 `/etc/opkg/distfeeds.conf` 里的域名换成 `archive.openwrt.org` 即可）） |
| aria2 | 已装并开启 RPC（`rpc-secret` 在 `/etc/aria2/aria2.conf`） |
| NAS 挂载 | `/mnt/nas` 已挂好（CIFS 挂 SMB 共享），队列脚本直接往里面写 |

### 拿 token

PikPak 网页版登录后，DevTools → Application → Local Storage → 找 `refresh_token` 或 `access_token`，存到 K3：

```sh
ssh root@<k3> "cat > /etc/pikpak.token && chmod 600 /etc/pikpak.token"
# 粘贴 token，Ctrl-D 结束
```

> token 是 JWT，有效期可能长达一年；不用了去 PikPak 后台「退出所有设备」即可失效。

## 部署

```sh
K3=root@192.168.2.1

# 三个脚本
cat tools/pikpak/pikpak-dl.sh    | ssh $K3 "cat > /etc/pikpak-dl.sh"
cat tools/pikpak/pikpak-queue.sh | ssh $K3 "cat > /etc/pikpak-queue.sh"
cat tools/pikpak/pikpak-watch.sh | ssh $K3 "cat > /etc/pikpak-watch.sh"
ssh $K3 "chmod +x /etc/pikpak-dl.sh /etc/pikpak-queue.sh /etc/pikpak-watch.sh"

# 队列页（CGI + 静态页）
cat tools/pikpak/pikpak-cgi      | ssh $K3 "cat > /www/cgi-bin/pikpak"
cat tools/pikpak/pikpak-page     | ssh $K3 "cat > /www/cgi-bin/pikpak-page"
cat tools/pikpak/queue.html      | ssh $K3 "mkdir -p /www/pikpak; cat > /www/pikpak/index.html"
ssh $K3 "chmod +x /www/cgi-bin/pikpak /www/cgi-bin/pikpak-page"

# 状态目录
ssh $K3 "mkdir -p /etc/pikpak-queue; touch /etc/pikpak-queue/{list.txt,seen.txt,pending.txt}"

# cron：每 5 分钟扫 aria2 死磁力，每 10 分钟跑队列
ssh $K3 "crontab -l | grep -v pikpak | { cat; echo '*/5 * * * * /etc/pikpak-watch.sh >/dev/null 2>&1'; echo '*/10 * * * * /etc/pikpak-queue.sh >/dev/null 2>&1'; } | crontab -"
```

AriaNg 入口：在 `/www/ariang/index.html` 的 `</body>` 前插一个按钮指向 `/cgi-bin/pikpak-page`（或者直接访问这个地址）。

## 用法

### 手动（一条链接一个文件）

```sh
# 分享链接：需要你先把分享「转存」到自己云盘（脚本按标题在盘里找已转存的那份）
/etc/pikpak-dl.sh "https://mypikpak.com/s/xxxx"

# 只取直链，不下载
/etc/pikpak-dl.sh --link "https://mypikpak.com/s/xxxx"

# 按文件名在云盘里找
/etc/pikpak-dl.sh "DLDSS-225-C"
```

### 自动（贴磁力就完事）

```
你在 AriaNg 里粘磁力
   ├─ 有源 → aria2 正常 BT 下载
   └─ 10 分钟拿不到元数据（公网死种）→ pikpak-watch 接管
        → 写进队列 → pikpak-queue 串行处理：
           1. 在云盘建离线下载任务
           2. 等云端完成，取文件直链
           3. 只保留最大文件（正片），云端同目录其它文件删掉
           4. aria2 下载到 /mnt/nas/AV/<番号>/
           5. 下完删云端副本，腾配额给下一个
```

队列页（AriaNg 右下角按钮或 `http://<k3>/cgi-bin/pikpak-page`）可以看当前任务、增删队列条目、置顶。

## 已实测的坑

| # | 现象 | 原因 | 解法 |
|---|---|---|---|
| 1 | API 返回 `Share Unavailable in Your Region` | PikPak 按 IP 地区限制，K3 直连是家宽 CN IP | 所有 API 调用加 `-x http://127.0.0.1:7890` 走本机代理（新加坡出口） |
| 2 | 用 `curl -d '{...}'` 调 API 报 `proto syntax error` / `invalid character` | PowerShell/Bash 的引号处理把 JSON 弄坏了 | 把 body 写到文件，用 `--data-binary @file` |
| 3 | 创建云下载任务报 `unexpected token "magnet:..."` | PikPak 的 `url` 字段是**嵌套对象** | `{"kind":"drive#file","name":"...","upload_type":"UPLOAD_TYPE_URL","url":{"url":"magnet:?..."},"parent_id":""}` |
| 4 | 云任务报 `file_space_not_enough` | 免费配额只有 6GB，一个 3-4GB 文件就占大半 | 串行处理：下完一个删一个云端副本；队列失败**不要丢条目**，保留重试 |
| 5 | 续传时挑错文件（下成了 15MB 的广告） | K3 的 busybox `sort -rn` **根本不排序**（原样输出） | 用 `jq '[.files[]|select(...)]|max_by(.size)'` 取最大文件 |
| 6 | aria2 RPC 传中文目录名，云盘里出现叫 `??` 的目录 | RPC 的 JSON 字符串编码被破坏 | 用 ASCII 路径，或者直接按**文件 ID** 取直链 |
| 7 | 队列页一直"加载中" | uhttpd **不把非表单 POST 的 body 转发给 CGI**，脚本 `head -c` 永远等不满 | CGI 改用 **GET + query string**，不读 stdin |
| 8 | 队列页脚本报 `Identifier 'top' has already been declared`，整个页面不执行 | `top` 是浏览器只读全局属性（`window.top`） | 函数改名（如 `moveTop`），避开 `top/parent/self/status/name/length` 这些全局名 |
| 9 | 改了页面但浏览器一直用旧版 | uhttpd 对静态文件只发 ETag/Last-Modified，不发 `Cache-Control` | 让页面也走 CGI 输出，加 `Cache-Control: no-store` |
| 10 | 下到一半 aria2 报 `Write disk cache flush failure` | NAS 的 SMB 会话空闲断开，写盘失败 | 队列脚本对 error 状态自动重试（回云端状态重新取直链），最多 3 次；NAS 侧用探活 cron 兜底 |
| 11 | 种子里混着广告片（`社 區 最 新 情 報.mp4` 之类），被扫成独立场景 | 云下载会把整个种子内容收进云盘 | 只下最大文件；下载前把云端同目录其它文件删掉（脚本已内置） |
| 12 | 下载几小时后突然 `Write disk cache flush failure`，NAS 挂载消失 | 老内核对 CIFS 1MB `rsize/wsize` 的拆分有 bug，`dmesg` 里是 `lib/iov_iter.c:979` 的 WARNING，直接把挂载搞崩 | 挂载参数降到大块：`rsize=65536,wsize=65536,actimeo=1`（见 `tools/pikpak/nas-mount.sh`） |
| 13 | 探活脚本每分钟跑，挂载还是会"看起来正常"但写不了 | `ls`／`cat` 会命中 dentry/页缓存，会话死了照样返回成功 | 探活改成**写入** `echo k3 > /mnt/nas/.k3health`，写失败才判定为死 |
| 14 | 云端任务明明建好了，`state` 却是空的，下一轮又去建新任务，配额被占满 | 创建接口有时只返回 `task_id`，没有 `.file.id` | 创建后按名字回查根目录拿 id；并在建任务前先**认领同名已存在文件夹** |
| 15 | 用 `DELETE /drive/v1/files/{id}?permanent=true` 删除，返回 200 但文件还在 | PikPak 的目录列表接口有缓存，配额才是准的；删除是异步 event | 判断是否删掉要看 `about.quota.usage` 而不是文件列表；批量删用 `POST /drive/v1/files:batchDelete` + `{"ids":[...]}` |
| 16 | 队列一夜之间"不动了"，日志里全是 API 超时或 `Insufficient cloud storage` | 机场域名被 DNS 污染（同一域名 3 个 DNS 给出 3 个不同 IP），所有节点端口超时——**代理断线，不是队列的问题** | 加代理健康检查（`/etc/proxy-health.sh` + `curl -f`）+ 队列每轮预检；根治要把节点 IP 直接写进配置（配 `sni` 域名），彻底绕开被污染的 DNS |
| 17 | 每轮都报 `Insufficient cloud storage`，但配额只用了 12MB | 免费账号是 **6GB**，而种子本身 8.8GB / 7.8GB，根本装不下；错误信息里的 "storage" 指的是这个文件的体积 | 建任务前查 `/drive/v1/tasks` 里同名历史任务的 `file_size`，超过配额直接记 `skipped.txt` 跳过，否则每轮都会新建一个必然失败的任务 |
| 18 | 任务越积越多，`quotas.cloud_download` 显示 `usage 4/5` | 每次失败重试都会新建一个 offline 任务，免费号只有 **5 个任务槽位** | 同上（先查历史再建）；另外任务删除接口 `DELETE /drive/v1/tasks/{id}` 返回 **501 unimplemented**，删不掉，只能等它自己过期 |
| 19 | 换机场后原有 anytls 节点全挂，但订阅里是 vmess+ws | 新订阅给的是 `vmess + ws`，`server` 是 CDN 域名、`ws-opts.headers.Host` 是虚拟主机名 | sing-box outbound 写 `transport: {type: ws, path: /, headers: {Host: ...}}`；**tag 保持 `anytls-*` 或统一改前缀时记得同步改 `auto-node.sh` 的 `NODES` 和 `api_switch` 里的前缀** |
| 20 | 凌晨挂载又死了：`nas-mount` 日志说 "mounted"，但 `/mnt/nas` 路径 404，`mount` 里还挂着 | `umount -l` 后 dentry 被释放，随后挂载挂到了"孤儿"上——挂载记录存在但路径不可达 | 重写 `nas-mount.sh`：`umount -l` 后**轮询 `/proc/mounts` 直到真的干净**，再 `rm -rf` + `mkdir` 重建挂载点，挂完必须写入验证，失败重试 3 轮 |
| 21 | 某些种子连任务都建不出来，日志只有 `Insufficient cloud storage`，看不到体积 | 文件体积超过 6GB 时 PikPak **直接拒绝建任务**，响应里没有 `file_size` | 建成功后先看 `task.file_size` 判体积；建失败则按名字计数，连续 3 次空间不足就记 `skipped.txt` 并跳过，否则会永久堵住队首 |
| 22 | 写 2.5GB 大文件时挂载崩掉，`dmesg` 里 `lib/iov_iter.c:979` WARNING 从 4 条涨到 8 条 | 默认 `cache=strict` 下大文件写入会踩到 4.14 内核的 CIFS 写路径 bug，会话直接被打死 | 挂载加 **`cache=none`**（直写路径）：实测 512MB / 1.5GB 写入零告警、约 34MB/s，会话稳定 |

## 限制与成本

- **免费号限速**：实测 300-500KB/s，3.5GB 的文件约 2 小时；多开连接无效（账户级限速）
- **配额 6GB**：只能串行，一个下完删一个
- **成功率取决于 PikPak 是否有缓存**：云端任务报错就跳过，不会卡队列
- **写 NAS 的路径必须稳**：SMB 一断，正在下的文件就会失败（脚本会重试，但进度可能倒退）

## 验证清单

```sh
# token 是否有效（应该返回文件列表 JSON）
TOK=$(cat /etc/pikpak.token)
curl -sS -x http://127.0.0.1:7890 -H "Authorization: Bearer $TOK" \
  -H "X-Client-ID: YUMx5nI8ZU8Ap8pm" -H "X-Device-ID: 7b3a1e5c9f2d4a8b" \
  "https://api-drive.mypikpak.com/drive/v1/files?limit=1" | head -c 120

# 直链解析（不下载）
/etc/pikpak-dl.sh --link "https://mypikpak.com/s/xxxx"

# 队列与状态
curl -sS "http://127.0.0.1/cgi-bin/pikpak?action=list" | head -c 200
cat /etc/pikpak-queue/state
logread | grep pikpak
```

## 安全

- token 存 `/etc/pikpak.token`（600），等价于账号读写权限；泄露就立刻在 PikPak 后台退出所有设备
- 队列页放在内网，未加鉴权；不要把这个端口/页面暴露到公网
- aria2 的 RPC secret 从 `/etc/aria2/aria2.conf` 读，不写死在任何脚本里
