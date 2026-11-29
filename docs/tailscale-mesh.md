# Tailscale 内网组网（K3 做 subnet router）

在刷好的 OpenWrt K3 上装 Tailscale，把家庭内网 `192.168.2.0/24` 接入 Tailscale 虚拟局域网。效果：**在外面（公司电脑/手机/笔记本）直接访问家里的 NAS、电视、路由器后台**，不需要公网 IP、不需要端口映射、不需要 DDNS。

- 实测环境：斐讯 K3（BCM4709C Cortex-A9，armv7l）+ OpenWrt 19.07.10（内核 4.14）
- 部署文件在 [tools/tailscale/](../tools/tailscale/)
- 与 [Xray TUN 透明网关](proxy-transparent-gateway.md) 共存，互不干扰（见"与透明网关共存"一节）

## 为什么用 Tailscale 而不是 WireGuard 直连

| | Tailscale | WireGuard 直连 |
|---|---|---|
| 公网 IP / 端口映射 | 不需要 | 需要（或靠 UPnP，多数光猫不给） |
| 双端都在 NAT 后 | 打洞失败自动走 DERP 中继，仍可用 | 基本不可用 |
| 地址管理 | 自动分配 `100.x.y.z` + MagicDNS | 手工规划 |
| 代价 | 依赖第三方控制面，打洞失败时速度受中继限制 | 完全自建，无第三方 |

K3 的家庭宽带在光猫 NAT 之后，公司网络更是完全不可控，所以选 Tailscale。

## 架构

```
   公司电脑 (100.a.b.c)                     家里
        │                                     │
        │  ┌──── Tailscale 控制面（登录/密钥分发/ACL）────┐
        └──┤                                              ├── K3 (k3-router, 100.x.y.z)
           └──── DERP 中继（打洞失败时的兜底）────────────┘        │ tailscale0
                                                                  │ 路由 192.168.2.0/24
                                                          ┌───────┴────────┐
                                                          │ 192.168.2.0/24 │
                                                          │ NAS  .108      │
                                                          │ 电视 .105      │
                                                          │ 路由 .1        │
                                                          └────────────────┘

   家里反向访问公司电脑：K3 直接连对方的 100.x 地址（无需对端开子网）
```

两个关键点：

1. **双方都是出站连接**，所以 NAT 后面也能建链；只有打洞彻底失败才退到 DERP 中继（延迟高、带宽受限，但能用）。
2. **子网路由需要在管理后台审批**，否则对端只能连到 K3 本身，进不了 `192.168.2.0/24`。

## 前置条件（实测）

| 项 | 要求 | 检查命令 |
|---|---|---|
| TUN 设备 | `/dev/net/tun` 存在 | `ls -l /dev/net/tun` |
| arm 兼容 | 官方 `tailscale_*_arm.tgz`（GOARM=5，软浮点） | `tailscaled --version` 能出版本号 |
| overlay 余量 | 压缩后约 **28MB**（tailscaled 15MB + tailscale 12.6MB） | `df -h /overlay` |
| 内存 | 常驻约 50MB，建议可用 ≥ 100MB | `free` |
| 控制面可达 | 能直连 `controlplane.tailscale.com:443`、`derp*.tailscale.com:443` | 见下方探测命令 |

```sh
# 控制面直连探测（K3 本地流量不走透明代理，所以这是真实结果）
for ip in <controlplane 的 IP> <derp 的 IP>; do
  nc $ip 443 </dev/null >/dev/null 2>&1 && echo "$ip OK" || echo "$ip blocked"
done
```

> 实测：本机网络下 Tailscale 控制面与 DERP 均直连可达，**不需要挂代理**。

## 部署步骤

### 1. 下载并压缩二进制

```sh
# 版本号可在 https://pkgs.tailscale.com/stable/ 查最新的 arm 包
curl -LO https://pkgs.tailscale.com/stable/tailscale_1.104.7_arm.tgz
tar xzf tailscale_1.104.7_arm.tgz
ls -lh tailscale_1.104.7_arm/       # tailscaled 36MB + tailscale 30MB，直接塞不进 K3
```

K3 的 overlay 只有 100MB、刷完系统剩十几 MB，**必须 UPX 压缩**（压缩比约 42%，两者合计约 28MB）：

```sh
upx --lzma -9 --force tailscaled tailscale
```

如果要腾空间：`/www` 里当年给电视装的 APK（VLC 47MB、DIYP 12.7MB、MyTV 5.4MB）刷完基本不再需要，**先备份到电脑再删**（`ssh root@k3 "cat /www/xxx.apk" > xxx.apk`，比 scp 省事，K3 没有 sftp-server）。

### 2. 安装文件

见 [tools/tailscale/](../tools/tailscale/)：

| 文件 | 安装位置 | 说明 |
|---|---|---|
| `tailscale.initd` | `/etc/init.d/tailscale` | procd 托管（开机自启 + respawn），`chmod +x` + `enable` |
| `tailscale-routes.sh` | `/etc/tailscale-routes.sh` | 补齐 `100.64.0.0/10` 路由（见坑 4），`chmod +x` |
| `firewall.tailscale.conf` | 追加到 `/etc/firewall.user` | 与透明网关共存必需（见坑 6、7） |

```sh
# 推送（K3 没有 sftp-server，用 cat 重定向）
cat tailscaled | ssh root@<k3> "cat > /usr/bin/tailscaled"
cat tailscale  | ssh root@<k3> "cat > /usr/bin/tailscale"
ssh root@<k3> "chmod +x /usr/bin/tailscaled /usr/bin/tailscale"

ssh root@<k3> "mkdir -p /var/run/tailscale /etc/tailscale"
cat tailscale.initd | ssh root@<k3> "cat > /etc/init.d/tailscale"
cat tailscale-routes.sh | ssh root@<k3> "cat > /etc/tailscale-routes.sh"
ssh root@<k3> "chmod +x /etc/init.d/tailscale /etc/tailscale-routes.sh"
ssh root@<k3> "/etc/init.d/tailscale enable && /etc/init.d/tailscale start"
```

### 3. 修好 DNS（坑 5）

`/tmp/resolv.conf.auto` 在部分固件里是**空的**，tailscaled 解析不了控制面域名：

```sh
echo "nameserver 127.0.0.1"  > /tmp/resolv.conf.auto   # 本机 dnsmasq
echo "nameserver 223.5.5.5" >> /tmp/resolv.conf.auto   # 兜底
```

### 4. 登录并发布子网

```sh
TS="/usr/bin/tailscale --socket=/var/run/tailscale/tailscaled.sock"

$TS up --advertise-routes=192.168.2.0/24 --accept-dns=false --hostname=k3-router
# → 输出 https://login.tailscale.com/a/xxxxxxxx ，浏览器打开登录同一账号
```

- `--accept-dns=false`：**保留家里的 dnsmasq**，别让 Tailscale 改 DNS（改了会打乱透明网关的分流）
- `--advertise-routes`：把家里网段播出去
- 想要 K3 访问公司电脑所在网段，再加 `--accept-routes`（只接受需要的路由，别全收）

### 5. 后台审批子网路由（最容易漏的一步）

<https://login.tailscale.com/admin/machines> → 找到 `k3-router` → `⋯` → **Edit route settings** → 勾选 `192.168.2.0/24` → 保存。

不审批的话：外面能 ping 通 K3 的 `100.x` 地址，但访问 `192.168.2.108` 会超时。

### 6. 开机自启 + 路由保活

`100.64.0.0/10` 路由由 `tailscale-routes.sh` 补，两种触发方式都加上：

```sh
# /etc/rc.local（注意：推送后必须 chmod +x，且 exit 0 放最后）
/etc/tailscale-routes.sh

# crontab：tun 重建/重启后自动补
*/5 * * * * /etc/tailscale-routes.sh
```

## 与透明网关共存（重点）

K3 同时跑着 Xray TUN 透明网关，它会把 LAN 客户端的流量打成 mark 0x2 送进 tun0。**Tailscale 的 `100.64.0.0/10` 如果被一起打标，就会被塞进代理隧道，永远连不上**。

需要三条规则（`tools/tailscale/firewall.tailscale.conf`）：

```sh
# 1) 把 Tailscale 网段排除在透明代理之外
iptables -t mangle -I XRAY_TUN 1 -d 100.64.0.0/10 -j RETURN

# 2) tailscale0 不属于任何 fw3 zone，FORWARD 默认 DROP，必须显式放行
iptables -I FORWARD 1 -i br-lan    -o tailscale0 -j ACCEPT
iptables -I FORWARD 1 -i tailscale0 -o br-lan   -j ACCEPT
```

外加 `ip route add 100.64.0.0/10 dev tailscale0`（见坑 4）。

顺序很重要：`RETURN` 必须排在 `MARK` 之前，所以用 `-I ... 1` 而不是 `-A`。

## 已实测的坑

| # | 现象 | 原因 | 解法 |
|---|---|---|---|
| 1 | 下载的 70MB 二进制怎么都传不进去，写文件报 `No space left on device` | overlay 只剩 12MB，而 `/tmp` 是 tmpfs（占内存） | UPX 压缩到 ~28MB，并清掉 `/www` 里不用的 APK（先备份） |
| 2 | `tailscaled` 一执行就 `Illegal instruction` | Cortex-A9 需**软浮点 GOARM=5** 构建（和 Xray 的 arm32-v5 同理；armv6/v7 构建会挂） | 用官方 `tailscale_*_arm.tgz`；顺带修正旧结论："K3 跑不了 Go 程序"不成立——GOARM=5 的 Go 程序可以跑（sing-box、tailscale 都实测可用） |
| 3 | `tailscale status` 永远带一条 health 警告：`Couldn't load match 'connmark'` | 内核缺 `xt_connmark` 模块，而 19.07 的 opkg 源已 EOL，装不上 `kmod-ipt-connmark` | 忽略即可：它只影响 **exit node / 中继** 的 connmark 规则；**纯 subnet 路由不受影响**（实测家里设备访问正常）。真需要可自行编译该 kmod |
| 4 | 登录成功、`100.100.100.100` 能通，但访问别的 `100.x` 全超时 | **tailscaled 在这套内核上没有自动加 `100.64.0.0/10` 路由**（`ip route show table 52` 里只有 `100.100.100.100`），流量落到默认路由出 WAN | `ip route add 100.64.0.0/10 dev tailscale0`，并写进 `tailscale-routes.sh` + cron 保活（tun 重建会丢） |
| 5 | `tailscaled` 起来后一直 Logged out，日志里解析控制面失败 | `/tmp/resolv.conf.auto` 是空文件（0 字节），Go 解析器没有 nameserver | 写入 `nameserver 127.0.0.1` + `nameserver 223.5.5.5` |
| 6 | 家里设备能 ping 通 K3 的 `100.x`，但访问家里 NAS 的 `192.168.2.108` 超时（从外部） | 子网路由没有在后台审批 | 后台 Edit route settings 勾选 `192.168.2.0/24` |
| 7 | 装了透明网关后，家里 PC 访问 `100.x` 直接超时 | `XRAY_TUN` 把 `100.64.0.0/10` 也打了 mark 0x2 → 进 tun0 → 被代理吞掉 | `XRAY_TUN` 链首条加 `-d 100.64.0.0/10 -j RETURN`（必须 `-I 1` 排在 MARK 之前） |
| 8 | 规则都加了，客户端访问 `100.x` 还是不通 | `tailscale0` 不在 fw3 zone 里，FORWARD policy DROP | `FORWARD -i br-lan -o tailscale0` 与反向各一条 ACCEPT |
| 9 | 公司电脑装完连不上，或速度很慢 | 公司网络封 UDP 41641 → 打洞失败，退到 DERP 中继 | 能连就先用；介意速度可换 DERP 区域（`tailscale debug derp` 看延迟） |
| 10 | 在公司电脑上装被 IT 通报 | 第三方组网工具通常违反公司终管规定 | 装之前先确认政策；宁可不用 |

## 验证清单

```sh
# K3 侧
TS="/usr/bin/tailscale --socket=/var/run/tailscale/tailscaled.sock"
$TS status                      # 自己在线，能看到其它节点
$TS ip -4                      # 100.x.y.z
ip route show | grep 100.64     # 100.64.0.0/10 dev tailscale0
ip route show table 52          # 100.100.100.100 dev tailscale0（MagicDNS）

# 家里 PC（同一 LAN）
ping 100.x.y.z                  # K3 的 Tailscale IP，应通
ping 100.100.100.100            # MagicDNS，应通

# 外部（公司电脑）
tailscale status                # 能看到 k3-router
ping 192.168.2.1                # K3 后台
curl -I http://192.168.2.108    # NAS 管理页（或按实际服务端口）
```

## 安全与注意事项

- **Tailscale 账号 = 网络权限**。开启 MFA，别把 auth key 提交进仓库或写进脚本。
- 子网路由被审批后，**整个 tailnet 的成员都能访问 `192.168.2.0/24`**。家里有 NAS/摄像头的话，去 ACL 里限制只允许特定设备访问该网段。
- 建议给 K3 节点加 tag（如 `tag:home-router`），用 ACL 而不是"全开"。
- 本文档中的节点 IP 均为占位符，实际值在你自己的后台可见。

## 降级行为

- tailscaled 崩溃：procd respawn；`100.64.0.0/10` 路由会丢，`*/5` cron 5 分钟内补回。
- 打洞失败：自动走 DERP 中继，功能不变、速度下降。
- 透明网关挂掉：Tailscale 自身走路由器本地流量，**不受影响**（反之亦然）。
