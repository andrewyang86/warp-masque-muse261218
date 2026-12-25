#!/usr/bin/env bash
# warp-masque.sh
# 纯 IPv4 VPS + 官方 Cloudflare WARP MASQUE 出口一键脚本
#
# 它做三件事:
#   1. 安装官方 cloudflare-warp,切到 MASQUE + 本地代理模式 (127.0.0.1:40000)
#   2. 用一个独立的 sing-box 小服务做"出口通道分发":
#        127.0.0.1:40001  只走 IPv4 WARP 出口
#        127.0.0.1:40002  IPv4+IPv6 双栈 WARP 出口 (优先 IPv6,无 AAAA 时回落 IPv4)
#        127.0.0.1:40003  只走 IPv6 WARP 出口 (绝不回落 IPv4,纯 IPv4 网站无法访问)
#        127.0.0.1:40004  IPv6 走 WARP + IPv4 保留 VPS 本地 IPv4 (域名在通道内经 WARP 解析)
#   3. 可选:自动把你的 sing-box / Xray 节点配置接上选定通道
#      (改前自动备份,改后自动校验,校验失败自动还原)
#
# 适用: Debian / Ubuntu, root 运行, x86_64 或 arm64
# 用法: chmod +x warp-masque.sh && sudo ./warp-masque.sh
set -uo pipefail

WARP_PORT=40000
V4_PORT=40001
DUAL_PORT=40002
V6_PORT=40003
FAMILY_PORT=40004
STATE_DIR=/etc/warp-masque
SHARED_STATE_DIR="${WARP_SHARED_STATE_DIR:-/etc/warp-shared}" # 与另一个 WARP 脚本共用:防两个脚本同时刷 IP 抢节点
ROUTER_BIN_DIR=/usr/local/lib/warp-masque
ROUTER_CONFIG="$STATE_DIR/router.json"
IP_HISTORY_FILE="${WARP_IP_HISTORY_FILE:-$STATE_DIR/ip-history.log}"
IP_MONITOR_SCRIPT="$ROUTER_BIN_DIR/ip-monitor.sh"
IP_MONITOR_SERVICE=warp-masque-ip-monitor
ROUTER_SERVICE=warp-masque-router
UNLOCK_DOMAINS="google.com googleapis.com gstatic.com youtube.com googlevideo.com ytimg.com chatgpt.com openai.com oaistatic.com oaiusercontent.com netflix.com nflxvideo.net nflximg.net disneyplus.com"
SCRIPT_URL="https://raw.githubusercontent.com/andrewyang86/warp-masque-muse261218/main/warp-masque.sh"
SHORTCUT_PATH="${WARP_SHORTCUT_PATH:-/usr/local/bin/wm}"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
info()  { printf '%s\n' "$*"; }
die()   { red "错误: $*"; exit 1; }

ask() { # ask "提示" "默认值" -> 输出用户输入
  local prompt="$1" def="${2:-}" ans=""
  if [ -n "$def" ]; then
    read -r -p "$prompt [$def]: " ans || true
    printf '%s' "${ans:-$def}"
  else
    read -r -p "$prompt: " ans || true
    printf '%s' "$ans"
  fi
}

confirm() { # confirm "提示" -> 0=yes
  local ans
  ans="$(ask "$1 (y/n)" "y")"
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

confirm_no() { # confirm_no "提示" -> 默认否,0=yes
  local ans
  ans="$(ask "$1 (y/n)" "n")"
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

install_shortcut() { # 安装快捷命令 wm:以后 SSH 里输 wm 就打开本脚本菜单(每次拉最新版)
  [ "$(id -u)" = "0" ] || return 0
  local existing=""
  existing="$(command -v wm 2>/dev/null || true)"
  if [ -n "$existing" ] && [ "$existing" != "$SHORTCUT_PATH" ]; then
    yellow "快捷命令 wm 已被占用 ($existing),不覆盖;继续用一键命令运行本脚本。"
    return 0
  fi
  if [ -f "$SHORTCUT_PATH" ] && ! grep -q "warp-masque shortcut" "$SHORTCUT_PATH" 2>/dev/null; then
    yellow "$SHORTCUT_PATH 已存在且不是本脚本的启动器,不覆盖。"
    return 0
  fi
  local is_new=1
  [ -f "$SHORTCUT_PATH" ] && is_new=0
  cat > "$SHORTCUT_PATH" <<EOF
#!/usr/bin/env bash
# warp-masque shortcut: 打开 warp-masque 脚本菜单(每次从 GitHub 拉最新版)
exec bash <(curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors $SCRIPT_URL) "\$@"
EOF
  chmod +x "$SHORTCUT_PATH"
  [ "$is_new" = "1" ] && green "快捷命令已安装:以后在 SSH 里直接输入 wm 回车,就能打开本脚本菜单。"
  return 0
}

remove_shortcut() { # 卸载时删掉本脚本的快捷命令(只删自己装的)
  if [ -f "$SHORTCUT_PATH" ] && grep -q "warp-masque shortcut" "$SHORTCUT_PATH" 2>/dev/null; then
    rm -f "$SHORTCUT_PATH"
    green "快捷命令 wm 已删除。"
  fi
}

require_root_debian() {
  [ "$(id -u)" = "0" ] || die "请用 root 运行: sudo ./warp-masque.sh"
  [ -r /etc/os-release ] || die "无法识别系统,本脚本只支持 Debian/Ubuntu"
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) : ;;
    *) die "本脚本只支持 Debian/Ubuntu,当前系统: ${ID:-未知}" ;;
  esac
  command -v systemctl >/dev/null 2>&1 || die "未找到 systemd,无法继续"
  # 精简版 Debian/Ubuntu 镜像常缺这些小工具,先一次性补齐,
  # 免得装到一半才因 gpg / lsb_release / ss 不存在而报错
  local pkgs=()
  command -v curl >/dev/null 2>&1 || pkgs+=(curl ca-certificates)
  command -v gpg >/dev/null 2>&1 || pkgs+=(gnupg)
  command -v ss >/dev/null 2>&1 || pkgs+=(iproute2)
  command -v python3 >/dev/null 2>&1 || pkgs+=(python3)
  command -v tar >/dev/null 2>&1 || pkgs+=(tar)
  if [ "${#pkgs[@]}" -gt 0 ]; then
    info "正在安装缺少的基础工具: ${pkgs[*]}"
    apt-get update && apt-get install -y "${pkgs[@]}" \
      || die "安装基础工具失败: ${pkgs[*]}"
  fi
}

port_owner() { # 输出占用端口的进程名(可能为空)
  ss -lntp 2>/dev/null | awk -v p=":$1" '$4 ~ p"$" {print}' | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -n1
}

check_ports() {
  local port owner
  for port in "$WARP_PORT" "$V4_PORT" "$DUAL_PORT" "$V6_PORT" "$FAMILY_PORT"; do
    owner="$(port_owner "$port")"
    [ -z "$owner" ] && continue
    case "$port:$owner" in
      "$WARP_PORT":warp-svc|"$V4_PORT":sing-box|"$DUAL_PORT":sing-box|"$V6_PORT":sing-box|"$FAMILY_PORT":sing-box) : ;;
      *) die "端口 $port 已被进程 $owner 占用,请先停掉它再运行本脚本" ;;
    esac
  done
}

install_warp() {
  if ! command -v warp-cli >/dev/null 2>&1; then
    info "正在安装官方 Cloudflare WARP 客户端..."
    mkdir -p /usr/share/keyrings
    curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
      | gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg \
      || die "下载 Cloudflare 软件源密钥失败"
    # 发行版代号优先从 /etc/os-release 读,不依赖 lsb_release 是否安装
    local codename
    codename="$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")"
    [ -n "$codename" ] || codename="$(lsb_release -cs 2>/dev/null || true)"
    [ -n "$codename" ] || die "无法识别系统版本代号,无法添加 Cloudflare 软件源"
    # Cloudflare 官方源只发布 LTS / 稳定版代号 (Debian 12/13,
    # Ubuntu 22.04/24.04/26.04)。非 LTS 的 Ubuntu (如 25.10 questing)
    # 直接用自身代号会因没有 Release 文件让 apt-get update 整体失败,
    # 还会在系统里留下一个坏源,所以映射到最近的受支持代号。
    case "$codename" in
      bookworm|trixie|jammy|noble|resolute) : ;;
      lunar|mantic|oracular|plucky|questing)
        yellow "Cloudflare 官方源不支持 $codename,改用 noble (Ubuntu 24.04 LTS) 的包"
        codename=noble ;;
      forky|sid)
        yellow "Cloudflare 官方源不支持 $codename,改用 trixie (Debian 13) 的包"
        codename=trixie ;;
      *)
        yellow "未确认 Cloudflare 官方源是否支持 $codename,先按此代号尝试" ;;
    esac
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $codename main" \
      > /etc/apt/sources.list.d/cloudflare-client.list
    if ! apt-get update; then
      # 别把坏源留在系统里,否则以后每次 apt-get update 都会报错
      rm -f /etc/apt/sources.list.d/cloudflare-client.list
      die "apt-get update 失败,已移除刚添加的 Cloudflare 软件源。把上面的报错发给作者,并注明你的系统版本 (cat /etc/os-release)"
    fi
    apt-get install -y cloudflare-warp || die "安装 cloudflare-warp 失败"
  else
    info "检测到已安装 warp-cli,跳过安装。"
  fi
  systemctl enable --now warp-svc >/dev/null 2>&1 || die "启动 warp-svc 服务失败"
  sleep 2

  # 没有注册过才注册;已有注册直接复用,避免刷注册被限速
  if ! warp-cli --accept-tos registration show >/dev/null 2>&1; then
    info "正在注册新的 WARP 账户..."
    warp-cli --accept-tos registration new || die "WARP 注册失败,稍等几分钟再试(可能被限速)"
  fi

  configure_and_connect_warp
}

configure_and_connect_warp() {
  # 先断开再改设置,确保 mode proxy 在 connect 之前生效,不接管整机路由;
  # 重跑选项 1 会重连并可能更换出口 IP,这是预期行为
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  warp-cli --accept-tos tunnel protocol set MASQUE || die "切换 MASQUE 协议失败"
  warp-cli --accept-tos mode proxy || die "切换本地代理模式失败"
  warp-cli --accept-tos proxy port "$WARP_PORT" || die "设置代理端口失败"
  warp-cli --accept-tos connect || die "WARP 连接失败"

  info "等待 WARP 连接..."
  local i
  for i in $(seq 1 15); do
    if curl -s --max-time 5 --socks5-hostname "127.0.0.1:$WARP_PORT" \
         https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'; then
      green "WARP MASQUE 已连接 (127.0.0.1:$WARP_PORT)"
      return 0
    fi
    sleep 2
  done
  die "WARP 连接超时,请运行 warp-cli status 查看状态"
}

reregister_warp() {
  require_root_debian
  command -v warp-cli >/dev/null 2>&1 || die "未检测到 warp-cli,请先选 1 一键安装"
  systemctl enable --now warp-svc >/dev/null 2>&1 || die "启动 warp-svc 服务失败"
  yellow "重新申请会删除当前 WARP 注册并换一个新出口,两个通道的出口 IP 都会变。"
  yellow "如果双栈通道现在是干净的,重新申请后不保证还干净;只 IPv4 通道送中、"
  yellow "双栈正常时不建议重新申请,继续用双栈通道即可。"
  yellow "频繁重新申请可能被 Cloudflare 限速,新出口也不保证不送中。"
  confirm_no "确定要删除当前注册并重新申请 WARP 吗?" || { info "已取消,当前出口保持不变"; return 0; }
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  # 上次重新申请若在注册新账户时失败,当前可能已无注册;此时跳过删除直接注册,
  # 否则 delete 报错会让重跑选项 6 永远到不了注册那一步
  if warp-cli --accept-tos registration show >/dev/null 2>&1; then
    info "正在删除当前 WARP 注册..."
    warp-cli --accept-tos registration delete || die "删除当前注册失败,请稍等几分钟再试"
  else
    info "当前没有 WARP 注册,直接重新申请..."
  fi
  info "正在重新申请 WARP 账户..."
  warp-cli --accept-tos registration new \
    || die "重新注册失败(可能被限速),等几分钟后重跑本脚本选 6 再试;在此之前 WARP 未连接"
  configure_and_connect_warp
  test_egress
  record_current_ipv6_unmarked "选项6重新申请账号"
  maybe_auto_reroll_or_finish
  green "重新申请完成。节点配置不用改,通道端口不变;如果新出口还是送中,不要连续反复申请,先等一段时间。"
}

singbox_version_ok() { # $1 = binary
  local v major minor
  v="$("$1" version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+' | head -n1)"
  [ -n "$v" ] || return 1
  major="${v%%.*}"; minor="${v##*.}"
  [ "$major" -gt 1 ] || { [ "$major" = "1" ] && [ "$minor" -ge 11 ]; }
}

ensure_router_binary() {
  mkdir -p "$ROUTER_BIN_DIR" "$STATE_DIR"
  if [ -x "$ROUTER_BIN_DIR/sing-box" ] && singbox_version_ok "$ROUTER_BIN_DIR/sing-box"; then
    return 0
  fi
  if command -v sing-box >/dev/null 2>&1 && singbox_version_ok "$(command -v sing-box)"; then
    cp "$(command -v sing-box)" "$ROUTER_BIN_DIR/sing-box"
    chmod +x "$ROUTER_BIN_DIR/sing-box"
    return 0
  fi
  info "未找到可用的 sing-box,正在下载官方最新版(只用于出口通道分发,不影响你的节点)..."
  local arch tag ver url tmp
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac
  tag="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest \
        | grep -m1 '"tag_name"' | cut -d'"' -f4)"
  [ -n "$tag" ] || die "获取 sing-box 最新版本失败"
  ver="${tag#v}"
  url="https://github.com/SagerNet/sing-box/releases/download/$tag/sing-box-$ver-linux-$arch.tar.gz"
  tmp="$(mktemp -d)"
  curl -fsSL "$url" -o "$tmp/sb.tar.gz" || die "下载 sing-box 失败: $url"
  tar -xzf "$tmp/sb.tar.gz" -C "$tmp" || die "解压 sing-box 失败"
  install -m 0755 "$tmp/sing-box-$ver-linux-$arch/sing-box" "$ROUTER_BIN_DIR/sing-box" \
    || die "安装 sing-box 失败"
  rm -rf "$tmp"
  green "已安装 sing-box $tag 到 $ROUTER_BIN_DIR/sing-box"
}

write_router_config() {
  mkdir -p "$STATE_DIR"
  cat > "$ROUTER_CONFIG" <<EOF
{
  "log": { "level": "warn" },
  "dns": {
    "servers": [
      { "type": "https", "tag": "dns-warp", "server": "1.1.1.1", "detour": "warp" }
    ]
  },
  "inbounds": [
    { "type": "socks", "tag": "in-v4",   "listen": "127.0.0.1", "listen_port": $V4_PORT },
    { "type": "socks", "tag": "in-dual", "listen": "127.0.0.1", "listen_port": $DUAL_PORT },
    { "type": "socks", "tag": "in-v6",   "listen": "127.0.0.1", "listen_port": $V6_PORT },
    { "type": "socks", "tag": "in-family", "listen": "127.0.0.1", "listen_port": $FAMILY_PORT }
  ],
  "outbounds": [
    { "type": "socks", "tag": "warp", "server": "127.0.0.1", "server_port": $WARP_PORT, "version": "5" },
    { "type": "direct", "tag": "direct" },
    { "type": "block", "tag": "block" }
  ],
  "route": {
    "rules": [
      { "inbound": "in-v4", "ip_version": 6, "action": "reject" },
      { "inbound": "in-v4", "action": "resolve", "server": "dns-warp", "strategy": "ipv4_only" },
      { "inbound": "in-v4", "outbound": "warp" },
      { "inbound": "in-dual", "action": "resolve", "server": "dns-warp", "strategy": "prefer_ipv6" },
      { "inbound": "in-dual", "outbound": "warp" },
      { "inbound": "in-v6", "ip_version": 4, "action": "reject" },
      { "inbound": "in-v6", "action": "resolve", "server": "dns-warp", "strategy": "ipv6_only" },
      { "inbound": "in-v6", "outbound": "warp" },
      { "inbound": "in-family", "action": "resolve", "server": "dns-warp", "strategy": "prefer_ipv6" },
      { "inbound": "in-family", "ip_cidr": ["::/0"], "outbound": "warp" },
      { "inbound": "in-family", "ip_cidr": ["0.0.0.0/0"], "outbound": "direct" }
    ],
    "final": "block"
  }
}
EOF
  "$ROUTER_BIN_DIR/sing-box" check -c "$ROUTER_CONFIG" \
    || die "通道分发配置校验失败,请把上面的报错发给作者"
}

install_router_service() {
  cat > "/etc/systemd/system/$ROUTER_SERVICE.service" <<EOF
[Unit]
Description=WARP MASQUE egress channel router (IPv4-only / dual-stack / IPv6-only)
After=network-online.target warp-svc.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=$ROUTER_BIN_DIR/sing-box run -c $ROUTER_CONFIG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$ROUTER_SERVICE" >/dev/null 2>&1
  systemctl restart "$ROUTER_SERVICE" || die "启动通道分发服务失败: journalctl -u $ROUTER_SERVICE -n 50"
  sleep 2
  systemctl is-active --quiet "$ROUTER_SERVICE" \
    || die "通道分发服务未运行: journalctl -u $ROUTER_SERVICE -n 50"
  green "出口通道已就绪:"
  green "  只 IPv4 出口      -> socks5://127.0.0.1:$V4_PORT"
  green "  IPv4+IPv6 双栈出口 -> socks5://127.0.0.1:$DUAL_PORT"
  green "  只 IPv6 出口      -> socks5://127.0.0.1:$V6_PORT"
  green "  IPv6 WARP+IPv4本地 -> socks5://127.0.0.1:$FAMILY_PORT"
}

record_ip_history() { # record_ip_history <通道> <出口IP> <Google结果>
  mkdir -p "$(dirname "$IP_HISTORY_FILE")" 2>/dev/null || return 0
  printf '%s\t%s\t%s\t%s\n' "${2:-获取失败}" "$1" "$3" "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S 北京时间(UTC+8)')" \
    >> "$IP_HISTORY_FILE" 2>/dev/null || true
}

show_ip_history() {
  if [ -s "$IP_HISTORY_FILE" ]; then
    info "最近 50 条出口 IP 记录 ($IP_HISTORY_FILE):"
    tail -n 50 "$IP_HISTORY_FILE"
  else
    yellow "还没有出口 IP 记录。选 1/6/8 或后台检测到自动跳 IP 后会记录当次 IPv6 和检测备注(通过/风险)。"
  fi
}

sync_last_ipv6() { # 同步后台监测的旧地址,不写选项8记录:选项1/6/刷IP换的地址不算自动跳IP
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  local v6
  v6="$(curl -s --max-time 10 --socks5-hostname "127.0.0.1:$DUAL_PORT" https://api6.ipify.org 2>/dev/null || true)"
  [ -n "$v6" ] && printf '%s\n' "$v6" > "$STATE_DIR/last-ipv6.txt" 2>/dev/null || true
}
update_last_result() { # 只更新通过/风险状态,不写选项8记录
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  sync_last_ipv6
  printf '%s\n' "$(( $(date +%s) + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  if [ "${TEST_FAIL:-1}" = "0" ]; then echo pass > "$STATE_DIR/last-result.txt"
  elif [ "${AUTO_REROLLING:-0}" != "1" ]; then echo risk > "$STATE_DIR/last-result.txt"; fi
}
record_current_ipv6_unmarked() { # $1 = 来源(选项1安装/重连、选项4测试 或 选项6重新申请账号);只记录地址,不做 y/n 标记
  local v6
  v6="$(curl -s --max-time 10 --socks5-hostname "127.0.0.1:$DUAL_PORT" https://api6.ipify.org 2>/dev/null)"
  local remark="检测通过"; [ "${TEST_FAIL:-1}" = "0" ] || remark="检测风险"
  record_ip_history "$1" "$v6" "$remark"
  [ -n "$v6" ] && printf '%s\n' "$v6" > "$STATE_DIR/last-ipv6.txt" 2>/dev/null || true
  if [ "$remark" = "检测通过" ]; then printf 'pass\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  elif [ "${AUTO_REROLLING:-0}" != "1" ]; then printf 'risk\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true; fi
  printf '%s\n' "$(( $(date +%s) + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  info "已记录本次 IPv6 出口($remark): ${v6:-获取失败}。"
}


install_ip_monitor() { # 后台每分钟检查 IPv6 出口,发现自动跳 IP 就全测并记录检测备注
  [ "$(id -u)" = "0" ] || return 0
  command -v systemctl >/dev/null 2>&1 || return 0
  [ -f "/etc/systemd/system/$ROUTER_SERVICE.service" ] || return 0
  mkdir -p "$ROUTER_BIN_DIR" "$STATE_DIR" 2>/dev/null || return 0
  cat > "$IP_MONITOR_SCRIPT" <<'EOS'
#!/usr/bin/env bash
# warp-masque IPv6 自动跳 IP 监测:每分钟由 systemd timer 调用一次
set -uo pipefail
STATE_DIR=/etc/warp-masque
HISTORY_FILE="$STATE_DIR/ip-history.log"
LAST_FILE="$STATE_DIR/last-ipv6.txt"
mkdir -p "$STATE_DIR" 2>/dev/null || exit 0
[ -f "$STATE_DIR/paused" ] && exit 0
# 自动刷 IP 进行中时不监测:刷的过程换的地址不算自动跳IP,刷完脚本会同步旧地址
flock -n "$STATE_DIR/reroll.lock" true 2>/dev/null || exit 0
# 另一个 WARP 脚本刷 IP 时也不监测:同机两条隧道可能共用同一 NAT 出口,重复探针/记录没意义
mkdir -p /etc/warp-shared 2>/dev/null || exit 0
flock -n /etc/warp-shared/reroll.lock true 2>/dev/null || exit 0

check_all() { # 跳 IP 后静默测 YouTube
  local port="$1" result code page parsed status reason stream_url stream_result stream_code stream_size
  page="$(curl -s --compressed --max-time 15 -H 'Content-Type: application/json' -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' -H 'X-YouTube-Client-Name: 3' -H 'X-YouTube-Client-Version: 20.10.38' --data '{"context":{"client":{"clientName":"ANDROID","clientVersion":"20.10.38","androidSdkVersion":34,"hl":"en","gl":"US"}},"videoId":"aqz-KE-bpKQ"}' -x "socks5h://127.0.0.1:$port" 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null || true)"
  [ -n "$page" ] || return 1
  parsed="$(printf '%s' "$page" | python3 -c '
import json, sys
try: d=json.load(sys.stdin)
except Exception: print(""); print(""); print(""); raise SystemExit
p=d.get("playabilityStatus") or {}
formats=(d.get("streamingData") or {}).get("adaptiveFormats") or []
url=next((f.get("url","") for f in formats if f.get("url")),"")
print(p.get("status","")); print((p.get("reason","") or "").replace(chr(10)," ")); print(url)
' 2>/dev/null || true)"
  status="$(printf '%s\n' "$parsed" | sed -n '1p')"; reason="$(printf '%s\n' "$parsed" | sed -n '2p')"; stream_url="$(printf '%s\n' "$parsed" | sed -n '3p')"
  printf '%s' "$reason" | grep -qi 'not a bot' && return 1
  [ "$status" = "OK" ] && [ -n "$stream_url" ] || return 1
  stream_result="$(curl -sL -o /dev/null -w '%{http_code} %{size_download}' --max-time 15 -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' -r "0-$((65536 + RANDOM % 65536))" -x "socks5h://127.0.0.1:$port" "$stream_url" 2>/dev/null || true)"
  stream_code="${stream_result%% *}"; stream_size="${stream_result##* }"
  { [ "$stream_code" = "200" ] || [ "$stream_code" = "206" ]; } && [ "${stream_size:-0}" -gt 0 ] 2>/dev/null || return 1
  return 0
}
v6="$(curl -s --max-time 10 --socks5-hostname 127.0.0.1:40002 https://api6.ipify.org 2>/dev/null || true)"
[ -n "$v6" ] || exit 0
last=""
[ -f "$LAST_FILE" ] && last="$(cat "$LAST_FILE" 2>/dev/null || true)"
if [ -z "$last" ]; then
  printf '%s\n' "$v6" > "$LAST_FILE"
  exit 0
fi
now="$(date +%s)"; yt_due=0
[ -f "$STATE_DIR/last-yt-due.txt" ] && yt_due="$(cat "$STATE_DIR/last-yt-due.txt" 2>/dev/null || echo 0)"
case "$yt_due" in ''|*[!0-9]*) yt_due=0 ;; esac
if [ "$v6" = "$last" ] && [ "$now" -ge "$yt_due" ]; then
  # IP 没跳也约每 8-14 分钟随机测一次 YouTube:同一 IP 后来被标记也能发现,间隔不整齐
  printf '%s\n' "$(( now + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  remark="检测风险"; check_all 40002 && remark="检测通过"
  prev=""; [ -f "$STATE_DIR/last-result.txt" ] && prev="$(cat "$STATE_DIR/last-result.txt" 2>/dev/null || true)"
  if [ "$remark" = "检测通过" ]; then
    printf 'pass\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  elif [ "$prev" != "risk-exhausted" ]; then
    printf '%s\t%s\t%s\t%s\n' "$v6" "定时检测风险" "$remark" "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S 北京时间(UTC+8)')" >> "$HISTORY_FILE" 2>/dev/null || true
    tmp_script="$(mktemp /tmp/warp-masque-reroll.XXXXXX.sh)"
    if curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors --max-time 60 https://raw.githubusercontent.com/andrewyang86/warp-masque-muse261218/main/warp-masque.sh -o "$tmp_script"; then
      WARP_AUTO_REROLL=1 bash "$tmp_script" || true
    fi
    rm -f "$tmp_script"
  else
    printf 'risk\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  fi
fi
if [ "$v6" != "$last" ]; then
  printf '%s\n' "$(( $(date +%s) + 480 + RANDOM % 361 ))" > "$STATE_DIR/last-yt-due.txt" 2>/dev/null || true
  remark="检测风险"; check_all 40002 && remark="检测通过"
  printf '%s\t%s\tfrom %s\t%s\t%s\n' "$v6" "自动检测IP变化" "$last" "$remark" \
    "$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M:%S 北京时间(UTC+8)')" >> "$HISTORY_FILE" 2>/dev/null || true
  printf '%s\n' "$v6" > "$LAST_FILE"
  prev=""; [ -f "$STATE_DIR/last-result.txt" ] && prev="$(cat "$STATE_DIR/last-result.txt" 2>/dev/null || true)"
  if [ "$remark" = "检测通过" ]; then
    printf 'pass\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  elif [ "$prev" != "risk-exhausted" ]; then
    # 从检测通过变成检测风险:启动自动刷 IP(最多 90 次选项1,含两次换账户)
    tmp_script="$(mktemp /tmp/warp-masque-reroll.XXXXXX.sh)"
    if curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors --max-time 60 https://raw.githubusercontent.com/andrewyang86/warp-masque-muse261218/main/warp-masque.sh -o "$tmp_script"; then
      WARP_AUTO_REROLL=1 bash "$tmp_script" || true
    fi
    rm -f "$tmp_script"
  else
    printf 'risk\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  fi
fi
EOS
  chmod +x "$IP_MONITOR_SCRIPT"
  cat > "/etc/systemd/system/$IP_MONITOR_SERVICE.service" <<EOF
[Unit]
Description=warp-masque IPv6 egress change monitor
After=network-online.target $ROUTER_SERVICE.service

[Service]
Type=oneshot
ExecStart=$IP_MONITOR_SCRIPT
TimeoutStartSec=7200
EOF
  cat > "/etc/systemd/system/$IP_MONITOR_SERVICE.timer" <<EOF
[Unit]
Description=Run warp-masque IPv6 monitor every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=10s
Unit=$IP_MONITOR_SERVICE.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now "$IP_MONITOR_SERVICE.timer" >/dev/null 2>&1 || true
}

remove_ip_monitor() { # 卸载时停掉自动跳 IP 监测;历史记录保留
  systemctl disable --now "$IP_MONITOR_SERVICE.timer" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$IP_MONITOR_SERVICE.service" \
        "/etc/systemd/system/$IP_MONITOR_SERVICE.timer" \
        "$IP_MONITOR_SCRIPT" "$STATE_DIR/last-ipv6.txt"
  systemctl daemon-reload >/dev/null 2>&1 || true
}

youtube_test() { # youtube_test <port> <label>;安卓客户端未登录播放+视频流检测
  local port="$1" label="$2" page parsed status reason stream_url stream_result stream_code stream_size
  page="$(curl -s --compressed --max-time 15 \
    -H 'Content-Type: application/json' \
    -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' \
    -H 'X-YouTube-Client-Name: 3' \
    -H 'X-YouTube-Client-Version: 20.10.38' \
    --data '{"context":{"client":{"clientName":"ANDROID","clientVersion":"20.10.38","androidSdkVersion":34,"hl":"en","gl":"US"}},"videoId":"aqz-KE-bpKQ"}' \
    -x "socks5h://127.0.0.1:$port" \
    'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null || true)"
  if [ -z "$page" ]; then
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 无响应,不能判断是否被标记"
    return 0
  fi
  parsed="$(printf '%s' "$page" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); print(""); print(""); raise SystemExit
p = d.get("playabilityStatus") or {}
formats = (d.get("streamingData") or {}).get("adaptiveFormats") or []
url = next((f.get("url", "") for f in formats if f.get("url")), "")
print(p.get("status", ""))
print((p.get("reason", "") or "").replace(chr(10), " "))
print(url)
' 2>/dev/null || true)"
  status="$(printf '%s
' "$parsed" | sed -n '1p')"
  reason="$(printf '%s
' "$parsed" | sed -n '2p')"
  stream_url="$(printf '%s
' "$parsed" | sed -n '3p')"
  if printf '%s' "$reason" | grep -qi 'not a bot'; then
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 被要求登录确认不是机器人,此出口被标记"
    return 0
  fi
  if [ "$status" != "OK" ]; then
    if [ -n "$status" ]; then
      TEST_FAIL=1; yellow "[$label] YouTube安卓端: 播放状态 $status,不能确认可正常播放"
    else
      TEST_FAIL=1; yellow "[$label] YouTube安卓端: 未拿到播放状态,不能判断是否被标记"
    fi
    return 0
  fi
  if [ -z "$stream_url" ]; then
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 播放状态 OK,但未拿到视频流地址,不能确认可播放"
    return 0
  fi
  stream_result="$(curl -sL -o /dev/null -w '%{http_code} %{size_download}' --max-time 15 \
    -H 'User-Agent: com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip' \
    -r "0-$((65536 + RANDOM % 65536))" -x "socks5h://127.0.0.1:$port" "$stream_url" 2>/dev/null || true)"
  stream_code="${stream_result%% *}"
  stream_size="${stream_result##* }"
  if { [ "$stream_code" = "200" ] || [ "$stream_code" = "206" ]; } && [ "${stream_size:-0}" -gt 0 ] 2>/dev/null; then
    green "[$label] YouTube安卓端: 可正常播放 (未登录,已取到 ${stream_size} 字节视频流)"
  else
    TEST_FAIL=1; yellow "[$label] YouTube安卓端: 播放状态 OK,但视频流获取失败 (HTTP ${stream_code:-无响应})"
  fi
}



test_egress() { # 只测 YouTube 安卓端(双栈通道)
  TEST_FAIL=0
  local v6
  v6="$(curl -s --max-time 10 --socks5-hostname "127.0.0.1:$DUAL_PORT" https://api6.ipify.org 2>/dev/null)"
  info "[双栈通道] IPv6出口: ${v6:-获取失败}"
  youtube_test "$DUAL_PORT" "双栈通道"
}

# ---------- 配置自动接入 ----------
# patch_config <singbox|xray> <config_path> <v4|dual|v6> <domains|all>
patch_config() {
  local core="$1" cfg="$2" channel="$3" scope="$4"
  [ -f "$cfg" ] || { red "配置文件不存在: $cfg"; return 1; }
  local backup="$cfg.bak-warp-$(date +%Y%m%d%H%M%S)"
  cp -a "$cfg" "$backup" || { red "备份失败: $cfg"; return 1; }
  info "已备份: $backup"

  if ! CORE="$core" CFG="$cfg" CHANNEL="$channel" SCOPE="$scope" \
       V4_PORT="$V4_PORT" DUAL_PORT="$DUAL_PORT" V6_PORT="$V6_PORT" FAMILY_PORT="$FAMILY_PORT" DOMAINS="$UNLOCK_DOMAINS" python3 - <<'PYEOF'
import json, os, sys

core = os.environ["CORE"]; cfg_path = os.environ["CFG"]
channel = os.environ["CHANNEL"]; scope = os.environ["SCOPE"]
v4_port = int(os.environ["V4_PORT"]); dual_port = int(os.environ["DUAL_PORT"]); v6_port = int(os.environ["V6_PORT"]); family_port = int(os.environ["FAMILY_PORT"])
domains = os.environ["DOMAINS"].split()
chosen = {"v4": "warp-masque-v4", "v6": "warp-masque-v6", "family": "warp-masque-family"}.get(channel, "warp-masque-dual")
TAGS = ("warp-masque-v4", "warp-masque-dual", "warp-masque-v6", "warp-masque-family")

try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"配置不是标准 JSON(可能带注释),脚本不敢自动改: {e}", file=sys.stderr)
    sys.exit(2)

if core == "singbox":
    outbounds = cfg.setdefault("outbounds", [])
    outbounds[:] = [o for o in outbounds if o.get("tag") not in TAGS]
    if not any(o.get("tag") == "direct" for o in outbounds):
        outbounds.append({"type": "direct", "tag": "direct"})
    outbounds.append({"type": "socks", "tag": "warp-masque-v4",
                      "server": "127.0.0.1", "server_port": v4_port, "version": "5"})
    outbounds.append({"type": "socks", "tag": "warp-masque-dual",
                      "server": "127.0.0.1", "server_port": dual_port, "version": "5"})
    outbounds.append({"type": "socks", "tag": "warp-masque-v6",
                      "server": "127.0.0.1", "server_port": v6_port, "version": "5"})
    outbounds.append({"type": "socks", "tag": "warp-masque-family",
                      "server": "127.0.0.1", "server_port": family_port, "version": "5"})
    route = cfg.setdefault("route", {})
    rules = route.setdefault("rules", [])
    rules[:] = [r for r in rules if r.get("outbound") not in TAGS]
    # 清掉上次 family 模式留下的 IPv4 直连规则和旧版 DNS 直连规则,避免重复/残留
    rules[:] = [r for r in rules if r not in (
        {"ip_version": 4, "outbound": "direct"},
        {"domain_suffix": domains, "ip_version": 4, "outbound": "direct"},
        {"network": "udp", "port": [53], "outbound": "direct"},
        {"action": "resolve", "strategy": "prefer_ipv6"})]
    # 插到 sniff / hijack-dns 等前置规则之后
    idx = 0
    while idx < len(rules) and rules[idx].get("action") in ("sniff", "hijack-dns", "resolve"):
        idx += 1
    if scope == "all":
        # final 只是兜底:排在前面的 direct / agsbx 自带 warp-out 等旧规则会先截流,
        # 让流量绕过所选通道(直连露 VPS 原 IP,或走共享 warp-out),必须清掉。
        # 只保留前置动作、私网直连和无 outbound 的动作规则。
        def keep_rule(r):
            if r.get("action") in ("sniff", "hijack-dns", "resolve", "reject"):
                return True
            if r.get("ip_is_private") is True and r.get("outbound") == "direct":
                return True
            return "outbound" not in r
        rules[:] = [r for r in rules if keep_rule(r)]
        if not any(r.get("ip_is_private") is True and r.get("outbound") == "direct" for r in rules):
            rules.insert(idx, {"ip_is_private": True, "outbound": "direct"})
            idx += 1
        # family 通道在分发器内经 WARP 解析域名再按地址族分流,
        # 节点核心不做 resolve,避免用 VPS 本地 DNS 解析而泄露原 IP
        route["final"] = chosen
    else:
        # 上次选过"全部流量"时 final 还指向 WARP 通道,不改回来的话
        # 这次选"只套解锁域名"也不会生效,全部流量仍走 WARP
        if route.get("final") in TAGS:
            route["final"] = "direct"
        rules.insert(idx, {"domain_suffix": domains, "outbound": chosen})
else:  # xray
    outbounds = cfg.setdefault("outbounds", [])
    outbounds[:] = [o for o in outbounds if o.get("tag") not in TAGS]
    if not any(o.get("tag") == "direct" for o in outbounds):
        outbounds.append({"tag": "direct", "protocol": "freedom"})
    outbounds.append({"tag": "warp-masque-v4", "protocol": "socks",
                      "settings": {"servers": [{"address": "127.0.0.1", "port": v4_port}]}})
    outbounds.append({"tag": "warp-masque-dual", "protocol": "socks",
                      "settings": {"servers": [{"address": "127.0.0.1", "port": dual_port}]}})
    outbounds.append({"tag": "warp-masque-v6", "protocol": "socks",
                      "settings": {"servers": [{"address": "127.0.0.1", "port": v6_port}]}})
    outbounds.append({"tag": "warp-masque-family", "protocol": "socks",
                      "settings": {"servers": [{"address": "127.0.0.1", "port": family_port}]}})
    routing = cfg.setdefault("routing", {})
    rules = routing.setdefault("rules", [])
    rules[:] = [r for r in rules if r.get("outboundTag") not in TAGS]
    rules[:] = [r for r in rules if r not in (
        {"type": "field", "ip": ["0.0.0.0/0"], "outboundTag": "direct"},
        {"type": "field", "domain": ["domain:" + d for d in domains],
         "ip": ["0.0.0.0/0"], "outboundTag": "direct"},
        {"type": "field", "network": "udp", "port": "53", "outboundTag": "direct"})]
    idx = 0
    while idx < len(rules) and (rules[idx].get("outboundTag") == "api"
                                or "api" in (rules[idx].get("inboundTag") or [])):
        idx += 1
    if scope == "all":
        private_rule = {"type": "field",
                        "ip": ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "::1/128"],
                        "outboundTag": "direct"}
        # 私网直连必须排在全量 WARP 规则前面;重跑时旧规则还在,
        # 先挪到前面再插全量规则,否则私网流量会被全量规则先匹配走 WARP
        if private_rule in rules:
            rules.remove(private_rule)
        rules.insert(idx, private_rule)
        # family 分流在分发器内完成;旧版 family 写入的 IPOnDemand 会让
        # Xray 用本地 DNS 先解析域名(泄露 VPS 原 IP),恢复为默认 AsIs
        if routing.get("domainStrategy") == "IPOnDemand":
            routing["domainStrategy"] = "AsIs"
        rules.insert(idx + 1, {"type": "field", "network": "tcp,udp", "outboundTag": chosen})
    else:
        if routing.get("domainStrategy") == "IPOnDemand":
            routing["domainStrategy"] = "AsIs"
        rules.insert(idx, {"type": "field",
                           "domain": ["domain:" + d for d in domains],
                           "outboundTag": chosen})

with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("配置已写入")
PYEOF
  then
    red "写入配置失败,已还原备份"
    cp -a "$backup" "$cfg"
    return 1
  fi

  # 校验,失败自动还原。二进制优先从正在运行的进程找(agsbx 等脚本装的核心
  # 不在 PATH 里,名字也可能不叫 xray/sing-box),找不到才查 PATH
  local ok=1 validated=0 bin=""
  bin="$(detect_running_binary "$core" "$cfg" || true)"
  if [ "$core" = "singbox" ]; then
    [ -z "$bin" ] && command -v sing-box >/dev/null 2>&1 && bin="$(command -v sing-box)"
    [ -z "$bin" ] && [ -x "$ROUTER_BIN_DIR/sing-box" ] && bin="$ROUTER_BIN_DIR/sing-box"
    if [ -n "$bin" ]; then
      validated=1
      "$bin" check -c "$cfg" && ok=0
    else
      yellow "未找到 sing-box 二进制,跳过校验,请自行确认配置"
      ok=0
    fi
  else
    [ -z "$bin" ] && command -v xray >/dev/null 2>&1 && bin="$(command -v xray)"
    if [ -n "$bin" ]; then
      validated=1
      "$bin" run -test -config "$cfg" >/dev/null 2>&1 || "$bin" -test -config "$cfg" >/dev/null 2>&1
      [ $? -eq 0 ] && ok=0
    else
      yellow "未找到 xray 二进制,跳过校验,请自行确认配置"
      ok=0
    fi
  fi
  if [ "$ok" != "0" ]; then
    red "配置校验失败,已自动还原备份: $backup"
    cp -a "$backup" "$cfg"
    return 1
  fi
  if [ "$validated" = "1" ]; then
    green "配置校验通过: $cfg"
  else
    yellow "配置已写入(未经核心校验): $cfg"
  fi
  return 0
}

core_exe_match() { # $1=singbox|xray $2=进程名(basename)
  if [ "$1" = "singbox" ]; then
    case "$2" in sing-box*) return 0 ;; *) return 1 ;; esac
  else
    case "$2" in xray*|v2ray*) return 0 ;; *) return 1 ;; esac
  fi
}

detect_running_config() { # $1=singbox|xray,从正在运行的进程命令行里找 -c/-config 指向的配置
  local core="$1" d exe base cfg dir cwd a i
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    core_exe_match "$core" "$base" || continue
    # 跳过本脚本自己的通道分发进程
    case "$exe" in */warp-masque/*) continue ;; esac
    cfg=""; dir=""
    for ((i=1; i<${#args[@]}; i++)); do
      a="${args[$i]}"
      case "$a" in
        -c|-config|--config) cfg="${args[$((i+1))]:-}" ;;
        -c=*|-config=*|--config=*) cfg="${a#*=}" ;;
        -C|--config-dir) dir="${args[$((i+1))]:-}" ;;
        -C=*|--config-dir=*) dir="${a#*=}" ;;
      esac
    done
    cwd="$(readlink "$d/cwd" 2>/dev/null || true)"
    if [ -n "$cfg" ]; then
      case "$cfg" in /*) ;; *) [ -n "$cwd" ] && cfg="$cwd/$cfg" ;; esac
      case "$cfg" in */warp-masque/*) continue ;; esac
      [ -f "$cfg" ] && { printf '%s' "$cfg"; return 0; }
    fi
    if [ -n "$dir" ]; then
      case "$dir" in /*) ;; *) [ -n "$cwd" ] && dir="$cwd/$dir" ;; esac
      local name
      for name in config.json sb.json xray.json; do
        [ -f "$dir/$name" ] && { printf '%s' "$dir/$name"; return 0; }
      done
    fi
  done
  return 1
}

detect_running_binary() { # $1=singbox|xray $2=配置文件路径,输出正在运行的核心二进制路径
  local core="$1" cfg="${2:-}" d exe base a hit
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    case "$exe" in */warp-masque/*) continue ;; esac
    # 进程命令行里带着正在改的配置文件,就是这个核心(名字可能叫 sb/xr 之类);
    # 否则退回按进程名匹配
    hit=0
    if [ -n "$cfg" ]; then
      for a in "${args[@]}"; do [ "$a" = "$cfg" ] && { hit=1; break; }; done
    fi
    [ "$hit" = "1" ] || core_exe_match "$core" "$base" || continue
    # argv[0] 可能是相对路径或自定义名字,用 /proc/<pid>/exe 拿真实路径
    local real
    real="$(readlink "$d/exe" 2>/dev/null || true)"
    [ -n "$real" ] && [ -x "$real" ] && { printf '%s' "$real"; return 0; }
    [ -x "$exe" ] && { printf '%s' "$exe"; return 0; }
  done
  return 1
}

detect_running_service() { # $1=singbox|xray,从运行进程的 cgroup 里找 systemd 服务名
  local core="$1" d exe base svc
  local -a args=()
  for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] && [ -r "$d/cgroup" ] || continue
    args=()
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    [ "${#args[@]}" -gt 0 ] || continue
    exe="${args[0]}"; base="${exe##*/}"
    core_exe_match "$core" "$base" || continue
    case "$exe" in */warp-masque/*) continue ;; esac
    svc="$(grep -oE '[A-Za-z0-9_.@-]+\.service' "$d/cgroup" 2>/dev/null | grep -v '^warp-masque-router\.service$' | head -n 1)"
    [ -n "$svc" ] && { printf '%s' "${svc%.service}"; return 0; }
  done
  return 1
}

detect_config() { # $1=singbox|xray,先查运行进程,再查常见路径
  local found
  found="$(detect_running_config "$1" || true)"
  [ -n "$found" ] && { printf '%s' "$found"; return 0; }
  local candidates=()
  if [ "$1" = "singbox" ]; then
    candidates=(/etc/sing-box/config.json /usr/local/etc/sing-box/config.json \
                "$HOME/sing-box/config.json" /etc/s-box/sb.json \
                /root/agsbx/sb.json "$HOME/agsbx/sb.json")
  else
    candidates=(/usr/local/etc/xray/config.json /etc/xray/config.json \
                /usr/local/x-ui/bin/config.json /etc/v2ray/config.json \
                /root/agsbx/xr.json "$HOME/agsbx/xr.json")
  fi
  local c
  for c in "${candidates[@]}"; do
    [ -f "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

restart_core_service() { # $1=singbox|xray $2=auto 时不询问直接重启
  local svc=""
  svc="$(detect_running_service "$1" || true)"
  if [ -n "$svc" ]; then
    :
  elif [ "$1" = "singbox" ]; then
    systemctl list-unit-files 2>/dev/null | grep -q '^sing-box\.service' && svc=sing-box
  else
    if systemctl list-unit-files 2>/dev/null | grep -q '^xray\.service'; then svc=xray
    elif systemctl list-unit-files 2>/dev/null | grep -q '^v2ray\.service'; then svc=v2ray; fi
  fi
  if [ -n "$svc" ]; then
    if [ "${2:-}" = "auto" ] || confirm "重启 $svc 服务使配置生效?"; then
      systemctl restart "$svc" && green "$svc 已重启" || red "$svc 重启失败: journalctl -u $svc -n 50"
    fi
  else
    yellow "未检测到对应的 systemd 服务,请手动重启你的节点核心"
  fi
}

refresh_router_if_installed() {
  # 老版本装的通道分发服务没有只 IPv6 通道;改接入前先把通道配置刷新到当前版本
  if [ -x "$ROUTER_BIN_DIR/sing-box" ] && [ -f "/etc/systemd/system/$ROUTER_SERVICE.service" ]; then
    write_router_config
    install_router_service
  fi
}

check_channel_before_patch() { # $1=channel;接入前先测通道,坏通道不接入,避免节点全断
  local port ip ip4 try
  case "$1" in
    v4) port=$V4_PORT ;;
    v6) port=$V6_PORT ;;
    family) port=$FAMILY_PORT ;;
    *) port=$DUAL_PORT ;;
  esac
  ip=""
  for try in 1 2; do
    ip="$(curl -s --max-time 8 --socks5-hostname "127.0.0.1:$port" https://api64.ipify.org 2>/dev/null)"
    [ -n "$ip" ] && break
    sleep 2
  done
  if [ -z "$ip" ]; then
    red "通道 127.0.0.1:$port 测试失败:拿不到出口 IP,先不接入,节点配置保持原样。"
    yellow "可先选菜单 4 测四个通道,或选菜单 7 解除接入恢复直连;确认是测试站点问题时才继续。"
    confirm_no "仍要把节点接入这个通道吗?"
    return $?
  fi
  green "通道 127.0.0.1:$port 测试通过,出口 IP: $ip"
  if [ "$1" = "family" ]; then
    ip4="$(curl -s --max-time 8 --socks5-hostname "127.0.0.1:$port" https://api.ipify.org 2>/dev/null)"
    if [ -n "$ip4" ]; then
      green "family 通道 IPv4 直连测试通过,出口 IP: $ip4 (应为 VPS 原 IPv4)"
    else
      red "family 通道 IPv4 直连测试失败:纯 IPv4 网站会打不开,先不接入,节点配置保持原样。"
      confirm_no "仍要把节点接入这个通道吗?"
      return $?
    fi
  fi
  return 0
}

patch_flow() { # $1=singbox|xray $2=quick 时快捷接入:双栈通道+全部流量+自动重启,不再逐项询问
  local core="$1" label cfg channel scope
  [ "$core" = "singbox" ] && label="sing-box" || label="Xray"

  if [ "$core" = "xray" ] && systemctl is-active --quiet x-ui 2>/dev/null; then
    yellow "检测到 3x-ui 面板正在运行:面板会覆盖手动改的 config.json。"
    yellow "请改在面板里操作:Xray 设置 -> 出站规则添加 socks 出站 127.0.0.1:$V4_PORT(只IPv4)"
    yellow "或 127.0.0.1:$DUAL_PORT(双栈)/127.0.0.1:$V6_PORT(只IPv6),再在路由规则里把解锁域名指向它。"
    confirm "仍然要脚本直接改配置文件吗?" || return 0
  fi

  cfg="$(detect_config "$core" || true)"
  if [ -n "$cfg" ]; then
    green "已自动检测到 $label 配置: $cfg"
  else
    yellow "未自动检测到 $label 配置(进程未运行或路径不常见)"
    cfg="$(ask "请输入 $label 配置文件路径" "")"
  fi
  [ -n "$cfg" ] || { red "未提供配置文件路径,跳过"; return 1; }

  if [ "${2:-}" = "quick" ]; then
    channel=dual
    scope=all
    info "$label 快捷接入:双栈 WARP 出口 (IPv4+IPv6) + 全部流量"
  else
    info "选择出口通道:"
    info "  1) 只 IPv4 WARP 出口"
    info "  2) IPv4+IPv6 双栈 WARP 出口 (推荐,优先 IPv6,无 IPv6 时回落 IPv4)"
    info "  3) 只 IPv6 WARP 出口 (绝不回落 IPv4,纯 IPv4 网站无法访问)"
    info "  4) IPv6 走 WARP + IPv4 保留 VPS 本地 IPv4 (双栈网站走干净 IPv6,纯 IPv4 网站用 VPS 原 IP)"
    case "$(ask "请输入序号" "2")" in
      1) channel=v4 ;;
      3) channel=v6 ;;
      4) channel=family ;;
      *) channel=dual ;;
    esac

    info "选择套 WARP 的范围:"
    info "  1) 只套解锁域名 (Google/ChatGPT/Netflix 等,推荐)"
    info "  2) 全部流量都套 WARP"
    case "$(ask "请输入序号" "1")" in
      2) scope=all ;;
      *) scope=domains ;;
    esac
  fi

  refresh_router_if_installed
  check_channel_before_patch "$channel" || { yellow "已跳过 $label 接入,配置未改动。"; return 1; }
  if [ "${2:-}" = "quick" ]; then
    patch_config "$core" "$cfg" "$channel" "$scope" && restart_core_service "$core" auto
  else
    patch_config "$core" "$cfg" "$channel" "$scope" && restart_core_service "$core"
  fi
}

unpatch_config() { # $1=singbox|xray $2=配置文件路径:删掉 warp-masque 出站和规则,恢复直连
  local core="$1" cfg="$2"
  [ -f "$cfg" ] || { red "配置文件不存在: $cfg"; return 1; }
  local backup="$cfg.bak-unwarp-$(date +%Y%m%d%H%M%S)"
  cp -a "$cfg" "$backup" && green "已备份: $backup"
  if ! CORE="$core" CFG="$cfg" python3 - <<'PYEOF'
import json, os, sys
core, cfg_path = os.environ["CORE"], os.environ["CFG"]
try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"配置不是标准 JSON(可能带注释),脚本无法自动修改: {e}", file=sys.stderr)
    sys.exit(1)

def is_warp(tag):
    return isinstance(tag, str) and tag.startswith("warp-masque")

cfg["outbounds"] = [o for o in cfg.get("outbounds", []) if not is_warp(o.get("tag"))]
if core == "singbox":
    route = cfg.setdefault("route", {})
    # 连同 family 模式的 IPv4 直连规则和旧版 DNS 直连规则一起移除,恢复原样
    route["rules"] = [r for r in route.get("rules", [])
                      if not is_warp(r.get("outbound"))
                      and r != {"ip_version": 4, "outbound": "direct"}
                      and r != {"network": "udp", "port": [53], "outbound": "direct"}
                      and r != {"action": "resolve", "strategy": "prefer_ipv6"}
                      and not (r.get("ip_version") == 4 and r.get("outbound") == "direct"
                               and "domain_suffix" in r)]
    if is_warp(route.get("final")):
        route["final"] = "direct"
else:
    routing = cfg.setdefault("routing", {})
    if routing.get("domainStrategy") == "IPOnDemand":
        routing["domainStrategy"] = "AsIs"
    routing["rules"] = [r for r in routing.get("rules", [])
                        if not is_warp(r.get("outboundTag"))
                        and r != {"type": "field", "ip": ["0.0.0.0/0"],
                                  "outboundTag": "direct"}
                        and r != {"type": "field", "network": "udp", "port": "53",
                                  "outboundTag": "direct"}
                        and not (r.get("ip") == ["0.0.0.0/0"]
                                 and r.get("outboundTag") == "direct" and "domain" in r)]

with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("WARP 接入已移除,恢复直连")
PYEOF
  then
    red "修改配置失败,已还原备份"
    cp -a "$backup" "$cfg"
    return 1
  fi

  # 用正在运行的核心校验,失败自动还原
  local bin=""
  bin="$(detect_running_binary "$core" "$cfg" || true)"
  if [ "$core" = "singbox" ]; then
    [ -z "$bin" ] && command -v sing-box >/dev/null 2>&1 && bin="$(command -v sing-box)"
    if [ -n "$bin" ] && ! "$bin" check -c "$cfg"; then
      red "配置校验失败,已自动还原备份: $backup"; cp -a "$backup" "$cfg"; return 1
    fi
  else
    [ -z "$bin" ] && command -v xray >/dev/null 2>&1 && bin="$(command -v xray)"
    if [ -n "$bin" ]; then
      "$bin" run -test -config "$cfg" >/dev/null 2>&1 || "$bin" -test -config "$cfg" >/dev/null 2>&1
      if [ $? -ne 0 ]; then
        red "配置校验失败,已自动还原备份: $backup"; cp -a "$backup" "$cfg"; return 1
      fi
    fi
  fi
  green "已恢复 VPS 原出口: $cfg"
  return 0
}

unpatch_flow() { # $1=singbox|xray
  local core="$1" label cfg
  [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
  cfg="$(detect_config "$core" || true)"
  if [ -n "$cfg" ]; then
    green "已自动检测到 $label 配置: $cfg"
  else
    yellow "未自动检测到 $label 配置(进程未运行或路径不常见)"
    cfg="$(ask "请输入 $label 配置文件路径" "")"
  fi
  [ -n "$cfg" ] || { red "未提供配置文件路径,跳过"; return 1; }
  unpatch_config "$core" "$cfg" && restart_core_service "$core"
}

auto_reroll_reconnect() { # 选项1等效:同账户重连换 IP
  ( configure_and_connect_warp ) >/dev/null 2>&1
}
auto_reroll_reregister() { # 选项6等效:删注册换新账户(无确认)
  (
    warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
    if warp-cli --accept-tos registration show >/dev/null 2>&1; then
      warp-cli --accept-tos registration delete >/dev/null 2>&1 || exit 1
    fi
    warp-cli --accept-tos registration new >/dev/null 2>&1 || exit 1
    configure_and_connect_warp
  ) >/dev/null 2>&1
}
auto_reroll_locked() { # 检测风险后自动刷:每账户重连最多30次,共3个账户90次;通过即停
  [ "${AUTO_REROLLING:-0}" = "1" ] && return 0
  require_root_debian
  mkdir -p "$STATE_DIR" "$SHARED_STATE_DIR" 2>/dev/null || return 0
  # 跨脚本锁:同机 MASQUE 与 WireGuard 可能共用同一 NAT 出口,两个脚本同时刷会互相抢 IP 和节点,只让一个刷
  if command -v flock >/dev/null 2>&1; then
    exec 8>"$SHARED_STATE_DIR/reroll.lock" 2>/dev/null || return 0
    if ! flock -n 8 2>/dev/null; then
      yellow "另一个 WARP 脚本正在刷 IP,本次不重复刷,也不抢节点。"
      return 0
    fi
  fi
  SHARED_REROLL_LOCK_HELD=1
  exec 9>"$STATE_DIR/reroll.lock" 2>/dev/null || return 0
  flock 9 2>/dev/null || true
  # 后台触发时先复测:另一个脚本可能刚刷到通过的 IP,别把干净 IP 又刷走
  if [ "${WARP_AUTO_REROLL:-0}" = "1" ]; then
    test_egress; update_last_result
    if [ "${TEST_FAIL:-1}" = "0" ]; then
      green "复测已通过(可能另一个脚本刚刷好),不重复刷 IP。"
      return 0
    fi
  fi
  AUTO_REROLLING=1
  local round attempt total=0
  yellow "检测风险,开始自动刷 IP:每账户重连最多 30 次,共 3 个账户最多 90 次,检测通过即停。"
  for round in 1 2 3; do
    if [ "$round" -gt 1 ]; then
      info "自动刷 IP:第 $round 个账户,重新注册..."
      if auto_reroll_reregister; then
        test_egress; update_last_result
        if [ "${TEST_FAIL:-1}" = "0" ]; then
          green "自动刷 IP 成功,新出口检测通过,停止刷 IP。"
          AUTO_REROLLING=0; record_current_ipv6_unmarked "刷IP完成" "${TEST_IPV6:-}"; reroll_finish; return 0
        fi
      else
        yellow "自动刷 IP:重新注册失败(可能被限速),继续尝试重连。"
      fi
    fi
    for attempt in $(seq 1 30); do
      total=$((total+1))
      info "自动刷 IP:第 $total/90 次重连(账户 $round,第 $attempt/30 次)..."
      auto_reroll_reconnect || yellow "本次重连失败,继续下一次。"
      sleep 3
      test_egress; update_last_result
      if [ "${TEST_FAIL:-1}" = "0" ]; then
        green "自动刷 IP 成功,新出口检测通过,停止刷 IP。"
        AUTO_REROLLING=0; record_current_ipv6_unmarked "刷IP完成" "${TEST_IPV6:-}"; reroll_finish; return 0
      fi
    done
  done
  printf 'risk-exhausted\n' > "$STATE_DIR/last-result.txt" 2>/dev/null || true
  yellow "自动刷 IP 90 次仍未检测通过,放弃,保留现有 IP。下次从检测通过变检测风险时再自动刷。"
  AUTO_REROLLING=0; record_current_ipv6_unmarked "刷IP完成" "${TEST_IPV6:-}"; reroll_finish
  return 0
}
auto_reroll() { ( auto_reroll_locked ); } # 子 shell 执行,刷完自动释放跨脚本锁和本脚本锁
reroll_finish_locked() { # 刷 IP 结束(成功或放弃)后直接执行选项3:双核心全部流量接入本通道并重启
  sync_last_ipv6
  info "自动刷 IP 结束,执行选项 3 快捷接入(sing-box + Xray 全部流量)..."
  patch_flow singbox quick </dev/null || true
  patch_flow xray quick </dev/null || true
}
reroll_finish() { # 另一个脚本刷 IP 时不抢节点;自己刷 IP 时已持有跨脚本锁,直接执行
  if [ "${SHARED_REROLL_LOCK_HELD:-0}" = "1" ]; then reroll_finish_locked; return 0; fi
  (
    mkdir -p "$SHARED_STATE_DIR" 2>/dev/null || exit 0
    if command -v flock >/dev/null 2>&1; then
      exec 8>"$SHARED_STATE_DIR/reroll.lock" 2>/dev/null || exit 0
      if ! flock -n 8 2>/dev/null; then
        yellow "另一个 WARP 脚本正在刷 IP,本次不执行选项 3 抢节点。"
        exit 0
      fi
    fi
    reroll_finish_locked
  )
}
toggle_pause() { # 菜单9:暂停/恢复本脚本后台监测+自动刷IP(通道本身不停)
  require_root_debian || return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  if [ -f "$STATE_DIR/paused" ]; then
    rm -f "$STATE_DIR/paused"
    green "已恢复:后台监测和自动刷 IP 重新工作。"
  else
    : > "$STATE_DIR/paused"
    yellow "已暂停休息:后台不再监测跳 IP、不再自动刷 IP、不抢节点。通道本身保持运行,手动选 1/4/6 仍可测,选菜单 4 开始刷。"
  fi
}
maybe_auto_reroll_or_finish() { # 选项1/6:通过直接执行选项3,风险自动刷(暂停时都不做)
  [ -f "$STATE_DIR/paused" ] && { yellow "本脚本已暂停(休息中),不自动刷 IP、不执行选项 3。选菜单 4 开始刷。"; return 0; }
  if [ "${TEST_FAIL:-1}" = "0" ]; then reroll_finish; else auto_reroll; fi
}
maybe_auto_reroll() { # 手动菜单1/4/6测出风险也自动刷(暂停休息时不刷)
  [ -f "$STATE_DIR/paused" ] && { yellow "本脚本已暂停(休息中),不自动刷 IP。选菜单 4 开始刷。"; return 0; }
  [ "${TEST_FAIL:-1}" = "0" ] && return 0
  [ "${AUTO_REROLLING:-0}" = "1" ] && return 0
  auto_reroll
}

install_all() {
  confirm_no "开始安装 WARP(MASQUE) + 四通道吗? (已装好时重跑可能重连并更换出口 IP)" \
    || { info "已取消安装,回到菜单"; return 0; }
  require_root_debian
  check_ports
  install_warp
  ensure_router_binary
  write_router_config
  install_router_service
  test_egress
  record_current_ipv6_unmarked "选项1安装/重连"
  maybe_auto_reroll_or_finish
  echo
  green "安装完毕。节点尚未接入 WARP,已回到菜单:选 2 逐项接入,或选 3 快捷接入;选 0 退出。"
}

uninstall_all() {
  require_root_debian
  # 先自动解除节点配置里的 WARP 接入并重启核心,恢复 VPS 原出口,
  # 再停通道服务,避免节点指着已停掉的通道连不上
  local core label cfg
  for core in singbox xray; do
    [ "$core" = "singbox" ] && label="sing-box" || label="Xray"
    cfg="$(detect_config "$core" || true)"
    if [ -n "$cfg" ] && [ -f "$cfg" ] && grep -q "warp-masque" "$cfg"; then
      info "检测到 $label 配置接了 WARP ($cfg),先解除接入..."
      if unpatch_config "$core" "$cfg"; then
        restart_core_service "$core" auto
      else
        yellow "$label 配置解除失败,已保留原配置;卸载后请用备份文件还原并重启核心"
      fi
    fi
  done
  remove_ip_monitor
  systemctl disable --now "$ROUTER_SERVICE" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$ROUTER_SERVICE.service"
  systemctl daemon-reload
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  remove_shortcut
  green "已停掉通道分发服务并断开 WARP,节点已恢复 VPS 原出口。"
  if confirm "同时卸载官方 cloudflare-warp 客户端吗?"; then
    apt-get remove -y cloudflare-warp || true
  fi
}

main_menu() {
  install_shortcut
  install_ip_monitor
  while true; do
  echo "==============================================="
  echo "  纯IPv4 VPS + MASQUE WARP 出口脚本"
  echo "  只IPv4通道: 127.0.0.1:$V4_PORT"
  echo "  双栈通道  : 127.0.0.1:$DUAL_PORT"
  echo "  只IPv6通道: 127.0.0.1:$V6_PORT"
  echo "  IPv6WARP+IPv4本地通道: 127.0.0.1:$FAMILY_PORT"
  echo "==============================================="
  echo "  1) 一键安装 WARP(MASQUE) + 四通道 (只安装,不接入节点)"
  echo "  2) 只改节点配置接入 (sing-box / Xray,逐项选择通道和范围)"
  echo "  3) 快捷接入 (sing-box + Xray 直接套双栈 WARP,全部流量,自动重启)"
  if [ -f "$STATE_DIR/paused" ]; then echo "  4) 开始刷 (当前:已暂停)"; else echo "  4) 暂停刷 (当前:刷 IP 工作中)"; fi
  echo "  5) 卸载 (自动先解除节点 WARP 接入,再停通道)"
  echo "  6) 出口送中时重新申请 WARP 账户 (换出口 IP)"
  echo "  7) 解除节点 WARP 接入,恢复 VPS 原出口 (保留 WARP 通道)"
  echo "  8) 查看 IPv6 记录 (先测 YouTube 并记录,风险自动刷;最近 50 条)"
  echo "  0) 退出"
  case "$(ask "请输入序号" "1")" in
    1) install_all ;;
    2)
      require_root_debian
      confirm "接入 sing-box 配置吗?" && patch_flow singbox
      confirm "接入 Xray 配置吗?" && patch_flow xray
      ;;
    3)
      require_root_debian
      patch_flow singbox quick
      patch_flow xray quick
      ;;
    4) toggle_pause ;;
    5) uninstall_all ;;
    6) reregister_warp ;;
    7)
      require_root_debian
      confirm "解除 sing-box 的 WARP 接入吗?" && unpatch_flow singbox
      confirm "解除 Xray 的 WARP 接入吗?" && unpatch_flow xray
      ;;
    8) test_egress; record_current_ipv6_unmarked "选项8查看记录"; maybe_auto_reroll; show_ip_history ;;
    0) info "已退出"; break ;;
    *) yellow "无效序号,请重新选择" ;;
  esac
  echo
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ "${WARP_AUTO_REROLL:-0}" = "1" ]; then
    auto_reroll
  else
    main_menu
  fi
fi
