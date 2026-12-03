# 机场换协议后的救场：sing-box（AnyTLS）+ 自动选点

[透明网关方案](proxy-transparent-gateway.md) 建立在「机场给 vmess 节点」的前提上。2026-11 起不少机场把可用节点换成了 **Hysteria2 / AnyTLS**，而 Xray 不支持这两个协议——老配置会表现为「代理进程正常、tun0 正常、DNS 正常，但所有流量都出不去」。

本文记录换协议后的改造：**保留原来的 Xray TUN/分流/DNS 不动，只在它下游挂一个 sing-box 负责新协议**，外加每 30 分钟测速自动换最快节点。

- 实测环境：斐讯 K3（BCM4709C Cortex-A9）+ OpenWrt 19.07.10（内核 4.14）
- 上游：Xray 26.11.9 arm32-v5（见 [proxy-transparent-gateway.md](proxy-transparent-gateway.md)）
- 下游：sing-box 1.12.0 linux-armv5（UPX 压缩后 8.9MB）
- 部署文件在 [tools/singbox/](../tools/singbox/)

## 判断：到底是协议不支持，还是节点本身挂了

先做三件事，顺序不能乱（否则会把「节点被墙」误判成「配置写错」）：

```sh
# 1) 影子测试：老 vmess 落地 IP 还活着吗（K3 本地流量不走代理，结果可信）
ping -c 2 <老节点 IP>                 # 全丢包 + connect 返回 EPERM ⇒ 基本是被墙
nc <老节点 IP> <端口> </dev/null      # 立刻返回 = TCP 通；挂住 = 被丢

# 2) 订阅里现在是什么协议
#    看节点链接前缀：vless:// / vmess:// / hysteria2:// / anytls://

# 3) 新协议端点通不通
nc <新节点 host> <端口> </dev/null    # 只测 TCP；hysteria2 是 UDP，这个测不出来
```

实测结果供参考：

| 现象 | 结论 |
|---|---|
| 老 vmess 落地 IP：ICMP 全丢、SYN 一律无回（`connect` 返回 EPERM = ICMP admin-prohibited） | 整批落地 IP 被墙，不是配置问题 |
| 订阅里出现 `hysteria2://` 与 `anytls://` | 机场已换协议，Xray 两种都不支持 |
| AnyTLS 端口 TCP 可连、Hysteria2 的 UDP 1443 在 K3 上收不到回包 | **K3 这条线只能走 AnyTLS**（PC 上同节点可用，说明是路由器本机 UDP 路径的问题） |

> 结论：不要重写整条链路。Xray 的 TUN、policy routing、sniffing、DNS 分流都是验证过的，**只把它的 proxy 出站换成指向 sing-box 的 socks5** 即可，改动面最小。

## 架构

```
LAN 客户端 ──▶ mangle mark 0x2 ──▶ table 100 (default dev tun0)
                                        │
                                    tun0 / Xray tun-in（分流、sniffing、DNS 不变）
                                        │
                     ┌──────────────────┴──────────────────┐
                     │ geoip:cn → direct                   │ 其余 → proxy
                     │                                     ▼
                     │                        socks5 127.0.0.1:1080
                     │                                     │
                     │                    sing-box（AnyTLS 出站）
                     │                                     │
                     │                              socks5 127.0.0.1:1081
                     │                        （javdb.com 专用，固定新加坡）
                     └─────────────────────────────────────┘
```

三处关键改动：

1. Xray `outbounds` 里原来的 vmess `proxy` → `socks` 指向 `127.0.0.1:1080`
2. 新增 `proxy-sg` → `127.0.0.1:1081`，`domain:javdb.com` 规则指过去（某些出口会被 javdb 返回 403）
   - 同理可以再加固定出口，例如 **DMM 必须日本 IP**：sing-box 加 `socks-jp`（1082）→ `anytls-japan`，xray 加
     `proxy-jp` → `127.0.0.1:1082`，规则 `domain:dmm.co.jp,domain:dmm.com → proxy-jp`（放在 `geoip:cn` 之前）
3. 删掉 `node-00..N` 出站与 `test-in-*` 入站（Xray 版的每节点测试口已无用），改由 sing-box 承担

## 部署 sing-box

### 1. 二进制

```sh
# 必须是 linux-armv5（GOARM=5）；v1.12.0 的 armv5 包只有 14.5MB
curl -LO https://github.com/SagerNet/sing-box/releases/download/v1.12.0/sing-box-1.12.0-linux-armv5.tar.gz
tar xzf sing-box-1.12.0-linux-armv5.tar.gz
upx --lzma -9 --force sing-box-1.12.0-linux-armv5/sing-box    # 39MB → 8.9MB
```

> 为什么不是最新版：1.14 的 armv5 二进制 74MB，K3 的 overlay 只有 100MB。1.12 够用且体积合适。**但 1.12 移除了 `dns` 入站类型**，所以 DNS 仍由 Xray 负责（见坑 4）。

### 2. 配置与开机自启

文件见 [tools/singbox/](../tools/singbox/)：

| 文件 | 安装位置 | 说明 |
|---|---|---|
| `gen_config.py` | PC | 从节点清单生成 config.json（多节点 + 每节点测试口 + selector + Clash API） |
| `nodes.example.conf` | 参考 | 节点清单模板（name / host / port / sni） |
| `singbox.initd` | `/etc/init.d/sing-box` | procd 托管，`START=95` **早于 xray 的 S99** |
| `auto-node.sh` | `/etc/k3-auto-node.sh` | 每 30 分钟测速 + 热切换（见下） |
| `select-node.sh` | `/etc/k3-select-node.sh` | 手动指定节点（走 Clash API，不重启） |

```sh
# 生成（密码从环境变量读，不要写进命令行历史/仓库）
export ANYTLS_PASSWORD='<你的密码>'
python tools/singbox/gen_config.py nodes.conf config.json

# 推送
cat config.json | ssh root@<k3> "cat > /etc/sing-box/config.json"
cat singbox.initd | ssh root@<k3> "cat > /etc/init.d/sing-box"
ssh root@<k3> "chmod +x /etc/init.d/sing-box && /etc/init.d/sing-box enable && /etc/init.d/sing-box start"
```

### 3. 让 Xray 改走 sing-box

用 `tools/singbox/xray-patch.py` 改现有 `/etc/xray/config.json`（只改 outbounds 与 javdb 规则，DNS/分流/routing 一律不动，幂等可重复跑）：

```sh
# 拿到当前配置的副本，本地打补丁
python tools/singbox/xray-patch.py xray-config.json -o config.new.json

# 推回去、校验、重启（xray 的 -test 会拒绝 BOM，确保本地写文件是 UTF-8 无 BOM）
cat config.new.json | ssh root@<k3> "cat > /etc/xray/config.json"
ssh root@<k3> "XRAY_LOCATION_ASSET=/usr/share/xray /usr/bin/xray run -test -config /etc/xray/config.json"
ssh root@<k3> "/etc/init.d/xray restart && sleep 3 && sh /etc/xray-tun-routes.sh"
```

补丁做的三件事：`proxy` → socks `127.0.0.1:1080`；新增 `proxy-sg` → socks `1081`；`domain:javdb.com` 规则指向 `proxy-sg`。同时清掉旧的多节点残留（`node-*` 出站、`test-in-*` 入站及其规则），避免它们指向已失效的 vmess 节点。

## 自动选点（每 30 分钟）

sing-box 原生有 `urltest`，但它只按 **RTT** 选，不看带宽——而实测同订阅各节点吞吐能差 50 倍，只看 ping 会选到「延迟低但龟速」的节点。所以用脚本自己测：

```
每 30 分钟：
  1. 全部节点各测一次延迟（GET http://ip-api.com/line/?fields=country，小请求）
  2. 延迟前二 + 当前节点，各下一份 1MB 测吞吐
     （http://cachefly.cachefly.net/1mb.test —— 这条线上能用的 http 测速源很少）
  3. 选吞吐最高者；若都 < 80KB/s 则退回最低延迟
  4. 通过 Clash API 热切换（PUT /proxies/auto，不重启、不断流）
```

防抖三条（1MB 采样噪声很大，缺一条就会来回跳）：

| 机制 | 取值 | 作用 |
|---|---|---|
| 保持阈值 | 当前节点吞吐 ≥ 最优的 75% 就不切 | 避免 10% 的抖动导致换节点 |
| 冷却期 | 切换后 45 分钟内不再切 | 30 分钟一轮 ⇒ 最多隔轮切 |
| 采样失败重试 | 当前节点延迟正常但 1MB 超时 → 重试一次，仍失败则保持 | 单次超时是噪声，不是节点挂了 |

日志：`logread | grep auto-node`

```sh
# 手动指定（下一轮 cron 可能覆盖）
/etc/k3-select-node.sh singapore
/etc/k3-select-node.sh            # 只看当前
```

## 已实测的坑

| # | 现象 | 原因 | 解法 |
|---|---|---|---|
| 1 | 代理进程正常、`tun0` 正常、DNS 正常，但所有站点超时 | 机场换了 Hysteria2/AnyTLS，Xray 不支持这两个协议 | 见架构：Xray 保留，proxy 出站改接 sing-box |
| 2 | K3 上 Hysteria2 四个节点全部握手失败（日志里 DNS 解析成功后就没了），PC 上同节点可用 | 路由器本机 UDP 1443 收不到回包（疑似线路对 UDP 限制）；QUIC 握手是静默超时，不报错 | 改用 AnyTLS（纯 TCP）；选节点时优先 TCP 协议 |
| 3 | 换成 AnyTLS 后，国内正常，国外域名解析一律 `No answer` | AnyTLS 是纯 TCP，**带不了 UDP**；Xray DNS 的国外回退是 `8.8.8.8`(UDP) | 回退改成 DoH：`https://1.1.1.1/dns-query`（走代理的 TCP 443） |
| 4 | 改成 DoH 后报 `x509: certificate signed by unknown authority` | K3 没有 CA 证书包，而 19.07 的 opkg 源已 EOL，装不上 `ca-certificates` | 把 PC 上 `certifi/cacert.pem` 推到 `/etc/ssl/certs/ca-certificates.crt`（Go 的默认信任路径），重启 xray |
| 5 | 想用 sing-box 自己当 DNS 服务，配置报 `unknown inbound type: dns` | sing-box 1.12 已移除 `dns` 入站类型 | 别折腾，DNS 留给 Xray（它的分流逻辑已验证） |
| 6 | 自动选点脚本每轮都「误判当前节点」，来回乱切 | Clash API 返回的 JSON 带空格（`"now": "anytls-xxx"`），正则写死成 `"now":"` 匹配不到 → 当前节点永远读成默认值 | 正则要容忍空格：`s/.*"now": *"\([a-z0-9-]*\)".*/\1/p` |
| 7 | 节点在两地之间反复横跳 | 1MB 单次采样的方差极大；且某个节点偶尔超时被当成「挂了」 | 75% 保持阈值 + 45 分钟冷却 + 失败重试（见上表） |
| 8 | javdb.com 在部分出口返回 **403** | 站点按地区/机房封锁出口（法国 403、新加坡 200） | 单独开一个入站（`socks-javdb` 1081）固定走新加坡出站，Xray 侧把 `domain:javdb.com` 指过去 |
| 9 | 装完 sing-box 后 overlay 满了，写文件报 `No space left` | 原版 39MB/74MB 二进制；overlay 只剩十几 MB | UPX 压缩（39MB→8.9MB）；再腾不出空间就清 `/www` 里不用的 APK |
| 10 | 重启 sing-box 时正在看的视频卡一下 | 重启会重建连接 | 用 Clash API 热切换，别重启进程 |
| 11 | K3 内存莫名紧张、`/tmp` 100%、写文件报 `No space left` | `/tmp` 是 tmpfs（吃内存）；之前遗留的 `logread -f > /tmp/cap.log` 一直写，涨到 251MB | `df -h /tmp` 查占用；`ls -l /proc/*/fd \| grep cap.log` 找写入者并 kill；根因通常是调试完忘了收尾 |
| 12 | `/overlay` 里 `xray run -test` 偶尔段错误 | 内存被 `/tmp` 吃掉后，新起测试实例申请内存失败 | 先清 `/tmp` 再测；每次改配置都 `xray run -test` 校验 |

## 验证清单

```sh
# 下游：sing-box 直出（用它的 http 入站测，绕开 xray）
http_proxy=http://127.0.0.1:11080 wget -q -O - http://ip-api.com/line/?fields=country,isp

# 链路：xray 的 7890 → socks → sing-box
http_proxy=http://127.0.0.1:7890 wget -q -O - http://ip-api.com/line/?fields=country,isp

# 每个节点的测试口（17900+i，仅本机）
http_proxy=http://127.0.0.1:17901 wget -q -O - http://ip-api.com/line/?fields=country

# 当前节点与热切换
printf 'GET /proxies/auto HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' | nc 127.0.0.1 9090
printf 'PUT /proxies/auto HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 26\r\nConnection: close\r\n\r\n{"name":"anytls-singapore"}' | nc 127.0.0.1 9090

# 客户端（LAN 内 PC）
curl -I https://www.google.com    # 204/200
curl -I https://javdb.com         # 200（走固定新加坡出口）
```

## 降级行为

- sing-box 挂掉：Xray 的 socks 出站连不上 → 国外全不可用，**国内直连不受影响**（分流规则仍在），procd 会 respawn sing-box
- 自动选点脚本挂掉/没跑：节点保持不变，只是不再优化
- 全部节点都不通：脚本保留当前节点不动（避免越切越糟），日志里能看到 `keep ... (speed sample failed)`
