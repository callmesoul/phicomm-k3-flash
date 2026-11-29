# tools/singbox — AnyTLS 下游 + 自动选点

按 [docs/proxy-anytls-auto-node.md](../../docs/proxy-anytls-auto-node.md) 部署所需的文件。适用场景：机场只提供 **Hysteria2 / AnyTLS**（Xray 不支持），需要在现有 Xray 透明网关下游挂一个 sing-box 负责这两种协议。

| 文件 | 安装位置 | 说明 |
|---|---|---|
| `gen_config.py` | PC | 从 `nodes.conf` 生成 sing-box 配置：每节点一个 AnyTLS 出站 + 一个测试口（`17900+i`）+ `auto` selector + Clash API（`127.0.0.1:9090`）；同时输出 `nodes.list` 给 `auto-node.sh` 用 |
| `nodes.example.conf` | 参考 | 节点清单模板（`name host port sni`）；**密码不进文件**，从 `ANYTLS_PASSWORD` 读 |
| `xray-patch.py` | PC | 改现有 Xray 配置：`proxy` 出站换成 socks `127.0.0.1:1080`、新增 `proxy-sg`(1081)、`javdb.com` 指过去、清掉 `node-*`/`test-in-*` 残留 |
| `singbox.initd` | `/etc/init.d/sing-box` | procd 托管，`START=95`（必须早于 xray 的 S99） |
| `auto-node.sh` | `/etc/k3-auto-node.sh` | 每 30 分钟：延迟筛全部节点 → 前二 + 当前节点测 1MB 吞吐 → 经 Clash API 热切换 |
| `select-node.sh` | `/etc/k3-select-node.sh` | 手动指定节点（同样走 API，不重启进程） |

## 一个最小可用的部署

```sh
K3=root@192.168.2.1

# 1) 生成（密码走环境变量，别进 shell 历史/仓库）
export ANYTLS_PASSWORD='<你的密码>'
python gen_config.py nodes.conf config.json --pin javdb=singapore

# 2) 装二进制（先 UPX 压缩：39MB -> 8.9MB，否则 K3 放不下）
cat sing-box | ssh $K3 "cat > /usr/bin/sing-box"
ssh $K3 "chmod +x /usr/bin/sing-box"

# 3) 装配置与服务
ssh $K3 "mkdir -p /etc/sing-box"
cat config.json  | ssh $K3 "cat > /etc/sing-box/config.json"
cat nodes.list   | ssh $K3 "cat > /etc/sing-box/nodes.list"
cat singbox.initd | ssh $K3 "cat > /etc/init.d/sing-box"
cat auto-node.sh  | ssh $K3 "cat > /etc/k3-auto-node.sh"
cat select-node.sh | ssh $K3 "cat > /etc/k3-select-node.sh"
ssh $K3 "chmod +x /etc/init.d/sing-box /etc/k3-auto-node.sh /etc/k3-select-node.sh;
         /etc/init.d/sing-box enable; /etc/init.d/sing-box start"

# 4) 改 Xray 出站并重启
python xray-patch.py config.json.new > /dev/null    # 本地先验证能生成
cat config.json.new | ssh $K3 "cat > /etc/xray/config.json"
ssh $K3 "XRAY_LOCATION_ASSET=/usr/share/xray /usr/bin/xray run -test -config /etc/xray/config.json &&
         /etc/init.d/xray restart; sleep 3; sh /etc/xray-tun-routes.sh"

# 5) 自动选点
ssh $K3 "echo '*/30 * * * * /etc/k3-auto-node.sh >/dev/null 2>&1' >> /etc/crontabs/root"
```

## 验证

```sh
# 下游直出（sing-box 自己的 http 入站）
http_proxy=http://127.0.0.1:11080 wget -q -O - http://ip-api.com/line/?fields=country,isp

# 整条链（xray 7890 -> socks -> sing-box）
http_proxy=http://127.0.0.1:7890 wget -q -O - http://ip-api.com/line/?fields=country,isp

# 当前节点 / 手动切换
/etc/k3-select-node.sh
/etc/k3-select-node.sh singapore

# 自动选点日志
logread | grep auto-node
```

## 注意

- **Hysteria2 在 K3 上多半跑不通**（UDP 1443 收不到回包，QUIC 静默超时）。如果订阅同时有 AnyTLS，只用 AnyTLS。
- AnyTLS 是纯 TCP，**带不了 UDP**：Xray DNS 的国外回退必须改成 DoH（`https://1.1.1.1/dns-query`），并且 K3 要补 CA 证书，见文档坑 3/4。
- 配置里的密码是敏感信息，`nodes.conf` 和生成的 `config.json` 都不要提交进仓库。
