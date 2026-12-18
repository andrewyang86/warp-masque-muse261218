# warp-masque-muse261218

MASQUE WARP egress script for IPv4 VPS

纯 IPv4 VPS 一键套官方 Cloudflare WARP（MASQUE 协议）出口，支持 sing-box 和 Xray 节点。

## 一键运行

在 VPS 上执行这一条命令即可（需要 Debian/Ubuntu、root 权限）：

```bash
sudo bash <(curl -fsSL https://raw.githubusercontent.com/andrewyang86/warp-masque-muse261218/main/warp-masque.sh)
```

如果 SSH 登录的本来就是 root 账号，可以去掉 `sudo`：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/andrewyang86/warp-masque-muse261218/main/warp-masque.sh)
```

> 注意：不要用 `curl ... | sudo bash` 的管道写法，脚本有交互菜单，管道会占用键盘输入。

## 功能

- 安装官方 Cloudflare WARP 客户端，切换到 MASQUE 协议 + 本地代理模式（`127.0.0.1:40000`），不接管整机路由，不影响 SSH 和节点入站
- 提供三个本地 SOCKS5 出口通道：
  - `127.0.0.1:40001`：只走 IPv4 WARP 出口
  - `127.0.0.1:40002`：IPv4+IPv6 双栈 WARP 出口（优先 IPv6，无 AAAA 时回落 IPv4）
  - `127.0.0.1:40003`：只走 IPv6 WARP 出口（绝不回落 IPv4，纯 IPv4 网站无法访问）
- 自动测试三个通道的出口 IP，并检测 Google 是否跳香港（送中）
- 可自动把 sing-box / Xray 节点配置接上选定通道，两种核心可分别选择：
  - 出口通道：只 IPv4 / IPv4+IPv6 双栈 / 只 IPv6
  - 套用范围：只套解锁域名（Google、YouTube、ChatGPT、Netflix 等）分流，或全部流量套 WARP
- 改配置前自动备份，改后自动校验，校验失败自动还原

## 菜单

运行脚本后按序号选择：

1. 一键安装 WARP（MASQUE）+ 三通道，并接入节点配置
2. 只改节点配置接入（sing-box / Xray）
3. 测试三个通道的出口 IP 和 Google 是否送中
4. 卸载
5. 出口送中时重新申请 WARP 账户（换出口 IP；三个通道都会变，双栈干净时不建议）

## 前提

- Debian / Ubuntu，x86_64 或 arm64
- root 权限运行
- 如果 Xray 由 3x-ui 面板管理，请在面板里添加 socks 出站（`127.0.0.1:40001`、`127.0.0.1:40002` 或 `127.0.0.1:40003`），面板会覆盖手动修改的配置文件
