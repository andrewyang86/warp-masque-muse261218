# warp-masque-muse261218

MASQUE WARP egress script for IPv4 VPS

纯 IPv4 VPS 一键套官方 Cloudflare WARP（MASQUE 协议）出口，支持 sing-box 和 Xray 节点。

## 一键运行

在 VPS 上以 root 执行这一条命令即可（需要 Debian/Ubuntu）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/andrewyang86/warp-masque-muse261218/main/warp-masque.sh)
```

> 注意：不要用 `curl ... | bash` 的管道写法，脚本有交互菜单，管道会占用键盘输入。

第一次运行后，脚本会自动安装快捷命令 `wm`（若该名字已被其他命令占用则不覆盖）。以后在 SSH 里直接输入 `wm` 回车，就能打开脚本菜单，每次自动拉取最新版。卸载（菜单 5）时会一并删除 `wm`。

## 功能

- 安装官方 Cloudflare WARP 客户端，切换到 MASQUE 协议 + 本地代理模式（`127.0.0.1:40000`），不接管整机路由，不影响 SSH 和节点入站
- 提供四个本地 SOCKS5 出口通道：
  - `127.0.0.1:40001`：只走 IPv4 WARP 出口
  - `127.0.0.1:40002`：IPv4+IPv6 双栈 WARP 出口（优先 IPv6，无 AAAA 时回落 IPv4）
  - `127.0.0.1:40003`：只走 IPv6 WARP 出口（绝不回落 IPv4，纯 IPv4 网站无法访问）
  - `127.0.0.1:40004`：IPv6 走 WARP + IPv4 保留 VPS 本地 IPv4（域名在通道内经 WARP 的 DoH 解析，不用本地 DNS）
- 自动测试四个通道的出口 IP，并检测 Google 是否跳香港（送中）
- 可自动把 sing-box / Xray 节点配置接上选定通道，两种核心可分别选择：
  - 出口通道：只 IPv4 / IPv4+IPv6 双栈 / 只 IPv6 / IPv6 走 WARP + IPv4 保留 VPS 本地 IPv4
  - 套用范围：只套解锁域名（Google、YouTube、ChatGPT、Netflix 等）分流，或全部流量套 WARP
- 改配置前自动备份，改后自动校验，校验失败自动还原

## 菜单

运行脚本后按序号选择：

1. 一键安装 WARP（MASQUE）+ 四通道（只安装，不接入节点；接入选 2 或 3）
2. 只改节点配置接入（sing-box / Xray，逐项选择通道和范围）
3. 快捷接入（sing-box + Xray 直接套双栈 WARP，全部流量，自动重启）
4. 测试四个通道的出口 IP 和 Google 是否送中
5. 卸载（自动先解除节点 WARP 接入并重启核心，再停通道服务）
6. 出口送中时重新申请 WARP 账户（换出口 IP；四个通道都会变，双栈干净时不建议）
7. 解除节点 WARP 接入，恢复 VPS 原出口（保留 WARP 通道，以后可再接入）

## 通道说明（备注）

脚本提供四个出口通道，接入 sing-box / Xray 配置时按序号选择，两种核心可分别选：

- **1) 只 IPv4**（`127.0.0.1:40001`）：只走 IPv4 WARP 出口。IPv4 出口是多人共用的 NAT 池，容易被 Google 判定为中国（送中、跳 google.com.hk），一般不推荐。
- **2) IPv4+IPv6 双栈**（`127.0.0.1:40002`，推荐）：优先走 IPv6 出口，目标网站没有 IPv6 地址时才回落 IPv4。Google 等大网站都有 IPv6 地址，实际走的是干净的 IPv6 出口。
- **3) 只 IPv6**（`127.0.0.1:40003`）：只走 IPv6 WARP 出口，绝不回落 IPv4，Google 看不到送中的 IPv4 出口；代价是纯 IPv4 网站直接连不上。
- **4) IPv6 走 WARP + IPv4 保留 VPS 本地 IPv4**：按目标地址族分流，IPv6 目标走只 IPv6 通道（`127.0.0.1:40003`），IPv4 目标用 VPS 原 IPv4 直连。双栈网站优先解析 IPv6、走干净的 WARP IPv6 出口，纯 IPv4 网站保留 VPS 原 IP，不经过容易送中的 WARP IPv4 池。域名在通道内经 WARP 的 DoH 解析，解析服务器看不到 VPS 原 IP。

切换通道不用重装 WARP：重新运行一键命令，选 **2**（只改节点配置接入），选核心后通道选对应序号，范围选 **1**（只套解锁域名）或 **2**（全部流量），最后确认重启核心服务。想直接把 sing-box 和 Xray 都套双栈 WARP、全部流量走 WARP 并自动重启，选 **3** 快捷接入，不再逐项询问。脚本会自动把通道分发服务刷新到最新版本，老版本安装的机器也能直接切到只 IPv6 通道。

如果某个解锁服务在只 IPv6 通道下打不开，多半是它只有 IPv4 地址，切回双栈通道（选项 2 里通道选 2，或直接选 3）即可。菜单选项 **4** 可以随时测试四个通道的出口 IP 和 Google 是否送中。

## 前提

- Debian / Ubuntu，x86_64 或 arm64
- root 权限运行
- 如果 Xray 由 3x-ui 面板管理，请在面板里添加 socks 出站（`127.0.0.1:40001`、`127.0.0.1:40002` 或 `127.0.0.1:40003`），面板会覆盖手动修改的配置文件
