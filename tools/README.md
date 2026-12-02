# 工具说明

## tftpd.py

极简 TFTP 服务器（RFC 1350，仅 RRQ/octet），专为 K3 CFE 刷机定制。只用 Python 3 标准库，无依赖。

**特性**：
- 监听 UDP 69，服务脚本所在目录下的文件
- 正确处理 K3 固件的"整块"问题：文件大小恰为 512 的整数倍时补发 0 字节结束块（K3 CFE 会干等，见 docs/pitfalls.md#2）
- 支持 blksize 选项协商（客户端带选项时回 OACK）

**用法**：

```bat
:: 1. 把固件 trx 放到本脚本同目录，改短名（如 k3.trx）
:: 2. 放行防火墙（管理员）：
netsh advfirewall firewall add rule name="TFTP-69" dir=in action=allow protocol=UDP localport=69
:: 3. 启动：
python tftpd.py
:: 4. 浏览器执行 do.htm（IP 改成本机实际 IP）：
:: http://192.168.2.1/do.htm?cmd=flash+-noheader+192.168.2.22:k3.trx+nflash0.trx
```

看到 `RRQ 'k3.trx' ...` 和 `完成！` 即传输成功。

## k3ssh.sh

SSH 助手，适配两个兼容性问题（见 docs/pitfalls.md#7）：

- OpenWrt 19.07 的 dropbear 只支持 ssh-rsa，而新版 Windows OpenSSH 默认禁用 → 自动加 `HostKeyAlgorithms=+ssh-rsa`
- root 默认空密码 → 自动管道送空密码，避免卡在密码提示

**用法**（Git Bash / WSL / MSYS2）：

```bash
./k3ssh.sh 192.168.2.1 'uci show wireless'
./k3ssh.sh 192.168.2.1 'iwinfo wlan0 assoclist'
```

> ⚠️ 依赖 root **空密码**。改完密码后本脚本不再适用，请用标准 `ssh` 登录；也正因如此，改密码是刷机后第一件事（docs/post-flash.md）。

## singbox/

机场只给 Hysteria2 / AnyTLS（Xray 不支持）时的救场方案：保留 Xray 的 TUN/分流/DNS，只在它下游挂一个 sing-box 负责新协议，外加每 30 分钟测速自动换最快节点。

```sh
export ANYTLS_PASSWORD='<密码>'          # 不进命令行、不进仓库
python singbox/gen_config.py nodes.conf config.json --pin javdb=singapore
python singbox/xray-patch.py /etc/xray/config.json -o config.new.json
```

含 `gen_config.py`（多节点 + 测试口 + selector 生成）、`auto-node.sh`（RTT+吞吐测速、经 Clash API 热切换）、`select-node.sh`（手动指定）、`singbox.initd`。

完整步骤与 12 条坑见 [singbox/README.md](singbox/README.md) 与 [docs/proxy-anytls-auto-node.md](../docs/proxy-anytls-auto-node.md)。

## tailscale/

把家庭网段接入 Tailscale 虚拟局域网（公司/外网直接访问家里 NAS、电视、路由器后台），含 procd 服务、`100.64.0.0/10` 路由保活脚本，以及与透明网关共存所需的防火墙片段：

```sh
# 二进制需先 UPX 压缩（70MB 塞不进 K3）
cat tailscaled | ssh root@192.168.2.1 "cat > /usr/bin/tailscaled"
```

完整步骤与坑见 [tailscale/README.md](tailscale/README.md) 与 [docs/tailscale-mesh.md](../docs/tailscale-mesh.md)。**注意**：装了透明网关就必须加 `100.64.0.0/10` 的 `RETURN` 规则，否则 Tailscale 流量会被代理隧洞吞掉。

## pikpak/

公网 BT 没有做种者的磁力链（aria2 永远 `0/0`）的救星：让 PikPak 云端离线下载，K3 再从云端把文件拉进 NAS。含手动下载脚本、串行队列、aria2 死种接管守护，以及一个队列管理页。

```sh
# 手动：分享链接 / 文件名（--link 只解析）
/etc/pikpak-dl.sh "https://mypikpak.com/s/xxxx"

# 自动：AriaNg 里正常加磁力，10 分钟拿不到元数据的会被自动接管
```

部署文件与坑见 [pikpak/README.md](pikpak/README.md) 与 [docs/pikpak-to-nas.md](../docs/pikpak-to-nas.md)。