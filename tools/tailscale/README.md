# tools/tailscale — K3 内网组网（subnet router）部署文件

按 [docs/tailscale-mesh.md](../../docs/tailscale-mesh.md) 部署 Tailscale、把家庭网段 `192.168.2.0/24` 接入 tailnet 所需的文件。

| 文件 | 安装位置 | 说明 |
|---|---|---|
| `tailscale.initd` | `/etc/init.d/tailscale` | procd 托管（开机自启 + 崩溃 respawn）；`START=90`，早于透明网关的 S99。`chmod +x` 后 `enable` |
| `tailscale-routes.sh` | `/etc/tailscale-routes.sh` | 补齐 `100.64.0.0/10` 路由——**这版内核上 tailscaled 不会自己加**，不加则所有 `100.x` 对端都不可达。幂等，可反复跑 |
| `firewall.tailscale.conf` | 追加到 `/etc/firewall.user` | ① 把 `100.64.0.0/10` 排除出 `XRAY_TUN` 打标链；② 放行 `br-lan ↔ tailscale0` 的 FORWARD |

## 二进制

官方静态包：<https://pkgs.tailscale.com/stable/> → `tailscale_<version>_arm.tgz`（**必须是 arm 包**，GOARM=5 软浮点；armv6/v7 在 Cortex-A9 上 Illegal instruction）。

未压缩的 `tailscaled`(36MB) + `tailscale`(30MB) 塞不进 K3 的 overlay，装之前先压缩：

```sh
upx --lzma -9 --force tailscaled tailscale    # 约 15MB + 12.6MB
```

## 安装（K3 没有 sftp-server，用 cat 重定向推送）

```sh
K3=root@192.168.2.1

cat tailscaled | ssh $K3 "cat > /usr/bin/tailscaled"
cat tailscale  | ssh $K3 "cat > /usr/bin/tailscale"
ssh $K3 "chmod +x /usr/bin/tailscaled /usr/bin/tailscale"

ssh $K3 "mkdir -p /var/run/tailscale /etc/tailscale"
cat tailscale.initd     | ssh $K3 "cat > /etc/init.d/tailscale"
cat tailscale-routes.sh | ssh $K3 "cat > /etc/tailscale-routes.sh"
cat firewall.tailscale.conf | ssh $K3 "cat >> /etc/firewall.user"

ssh $K3 "chmod +x /etc/init.d/tailscale /etc/tailscale-routes.sh"
ssh $K3 "/etc/init.d/tailscale enable && /etc/init.d/tailscale start"
```

然后补 DNS、登录、发布子网：

```sh
ssh $K3 'echo "nameserver 127.0.0.1" > /tmp/resolv.conf.auto;
         echo "nameserver 223.5.5.5" >> /tmp/resolv.conf.auto'
ssh $K3 '/usr/bin/tailscale --socket=/var/run/tailscale/tailscaled.sock \
         up --advertise-routes=192.168.2.0/24 --accept-dns=false --hostname=k3-router'
# → 浏览器打开输出的 https://login.tailscale.com/a/... 完成登录
# → 后台 https://login.tailscale.com/admin/machines 审批 192.168.2.0/24
```

最后把路由保活加上：

```sh
# /etc/rc.local 里加一行（注意 chmod +x，且 exit 0 要放最后）
/etc/tailscale-routes.sh

# crontab
*/5 * * * * /etc/tailscale-routes.sh
```

## 验证

```sh
TS="/usr/bin/tailscale --socket=/var/run/tailscale/tailscaled.sock"
$TS status                      # 自己在线
ip route show | grep 100.64     # 100.64.0.0/10 dev tailscale0
ping 100.100.100.100            # MagicDNS，应通

# 同一 LAN 的电脑
ping <k3 的 100.x 地址>          # 应通

# 外部节点（比如公司电脑）
ping 192.168.2.1                # 审批子网路由后应通
```

## 已知限制

- `tailscale status` 会常驻 health 警告（缺 `xt_connmark`）：只影响 exit node / 中继，subnet 路由不受影响。
- 公司网络若封 UDP 41641，会退到 DERP 中继：可用但延迟高。
