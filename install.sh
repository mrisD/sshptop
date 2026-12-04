#!/usr/bin/env bash
# ============================================================================
#  natapp + SSH 一键安装脚本
#  在被 SSH 的那台 Linux 上执行（不需要 root）
#
#    bash install.sh --token <TCP隧道authtoken>
#
#  完成的事：
#    1. 检查本机 sshd 是否在监听
#    2. 安装 natapp 客户端到 ~/natapp（缺 curl 会提示）
#    3. 生成 ~/natapp/run-tunnel.sh（启动/重启）和 ~/natapp/status.sh（看地址）
#    4. 后台拉起隧道，轮询状态行确认 online（远程端口残留会被自动重试）
#    5. 校验隧道 local= 是不是 127.0.0.1:<ssh端口>，不是就直接报错并告诉你怎么改
#    6. 打印公网地址 + 客户端侧该用的 ssh 命令
#       （开机自启默认**不装**；需要常驻再加 --autostart 写 crontab @reboot）
#
#  选项
#    --token <16位>     TCP 隧道的 authtoken（必填，也可用环境变量 NATAPP_TOKEN）
#    --ssh-port <n>     sshd 端口，默认 22
#    --wait <秒>        等 online 的最长秒数，默认 60（超时后会自动做 DNS/连通性自检）
#    --autostart        写 crontab @reboot 开机自启（默认不写；之前装过会被清掉）
#    --no-autostart     显式不写自启（= 默认行为，保留了兼容旧命令）
#    --stop-old <目标>  安装前先 ssh 到旧机器把占用同一条隧道的客户端停掉
#                       例如 --stop-old pi@192.168.1.50（需要能免密钥 ssh 过去）
#    --force            跳过网络自检 / 冲突检查，强行继续（不推荐）
#    --harden           顺便关掉密码登录（需要 sudo 密码）
#    --json             只输出一行 JSON 结果（人类日志走 stderr）
#    --status           只打印当前隧道状态
#    --restart          只重启隧道
#    --uninstall        停掉隧道并移除开机自启（保留 ~/natapp 里的文件）
#    -h | --help        看帮助
#
#  注意：authtoken 必须是「协议 = TCP」那条隧道的；Web 隧道的 token 不能跑 SSH。
# ============================================================================
set -uo pipefail

DIR="${NATAPP_INSTALL_DIR:-$HOME/natapp}"
LOG="$DIR/natapp.log"
PIDF="$DIR/natapp.pid"
LAUNCHER="$DIR/run-tunnel.sh"
STATUS_SH="$DIR/status.sh"
STATE="$DIR/install.env"

TOKEN="${NATAPP_TOKEN:-}"
SSH_PORT=22
AUTOSTART=0
HARDEN=0
MODE=install
JSON=0
OUT=1
WAIT=60
STOP_OLD=""
FORCE=0

# ---------------------------------------------------------------- 输出 ----
[ -t 1 ] && TTY=1 || TTY=0
_c() {
  local code="$1"; shift
  if [ "$TTY" = 1 ] && [ "$JSON" = 0 ]; then printf '\033[%sm%s\033[0m\n' "$code" "$*" >&"$OUT"; else printf '%s\n' "$*" >&"$OUT"; fi
}
ok()   { _c 32 "[ok] $*"; }
info() { _c 36 "[i]  $*"; }
warn() { _c 33 "[!]  $*"; }
fail() { _c 31 "[x]  $*"; }
json_emit() { printf '%s\n' "$1"; }
json_err() {
  [ "$JSON" = 1 ] || return 0
  printf '{"status":"error","message":"%s"}\n' "$(printf '%s' "$*" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}
die() { fail "$*"; json_err "$*"; exit 1; }
usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

# ------------------------------------------------------------ 参数解析 ----
while [ $# -gt 0 ]; do
  case "$1" in
    --token)        TOKEN="${2:-}"; shift 2 ;;
    --token=*)      TOKEN="${1#*=}"; shift ;;
    --ssh-port)     SSH_PORT="${2:-}"; shift 2 ;;
    --ssh-port=*)   SSH_PORT="${1#*=}"; shift ;;
    --wait)         WAIT="${2:-}"; shift 2 ;;
    --wait=*)       WAIT="${1#*=}"; shift ;;
    --autostart)    AUTOSTART=1; shift ;;
    --no-autostart) AUTOSTART=0; shift ;;
    --harden)       HARDEN=1; shift ;;
    --stop-old)     STOP_OLD="${2:-}"; shift 2 ;;
    --stop-old=*)   STOP_OLD="${1#*=}"; shift ;;
    --force)        FORCE=1; shift ;;
    --json)         JSON=1; shift ;;
    --status)       MODE=status; shift ;;
    --restart)      MODE=restart; shift ;;
    --uninstall)    MODE=uninstall; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "未知参数: $1（用 --help 看用法）" ;;
  esac
done
[ "$JSON" = 1 ] && OUT=2

# 装过一次后，token / 端口从 state 里补（命令行显式给的优先）
if [ -f "$STATE" ]; then
  st_token="$(sed -n 's/^STATE_TOKEN=//p' "$STATE" 2>/dev/null | tail -n 1)"
  st_port="$(sed -n 's/^STATE_SSH_PORT=//p' "$STATE" 2>/dev/null | tail -n 1)"
  [ -z "$TOKEN" ] && [ -n "${st_token:-}" ] && TOKEN="$st_token"
  [ "$SSH_PORT" = 22 ] && [ -n "${st_port:-}" ] && SSH_PORT="$st_port"
fi

# -------------------------------------------------------- 状态行工具 ----
read_online() { # read_online [起始行号] -> 最后一条 status=online 行
  local from="${1:-1}"
  [ -f "$LOG" ] || return 1
  tail -n "+$from" "$LOG" 2>/dev/null | grep -a 'status=online' | tail -n 1
}
read_error() { # read_error [起始行号] -> 最后一条 status=error 行
  local from="${1:-1}"
  [ -f "$LOG" ] || return 1
  tail -n "+$from" "$LOG" 2>/dev/null | grep -a 'status=error' | tail -n 1
}
field() { printf '%s\n' "$1" | sed -n "s/.*[ ]${2}=\([^ ]*\).*/\1/p"; }
plain_fwd() { printf '%s' "${1#tcp://}"; }

explain_error() { # explain_error <reason>
  case "$1" in
    already_registered) info "同一个 token 正在另一台机器上跑：加 --stop-old 用户@旧机IP 让我先把它停掉，或去那台机器杀掉 natapp" ;;
    tcp_port_in_use|udp_port_in_use) info "远程端口还被占用（通常是上一个客户端没释放完），等几秒重试；一直这样就换一个远程端口" ;;
    token_invalid|auth_rejected) info "token 不对：确认复制的是「协议 = TCP」那条隧道的 authtoken" ;;
    traffic_exhausted|trial_ended|tunnel_expired|arrears|account_locked) info "套餐/流量/账号问题：去 natapp.cn 控制台看这条隧道" ;;
    auth_unreachable|disconnected|connection_stale|server_error) info "网络问题：检查本机能否访问 https://auth.natapp.cn" ;;
    *) info "详细日志: tail -n 50 $LOG" ;;
  esac
}

# 等 online 超时时用来自查，基本对齐 natapp 自己的 network-diag
diag_connectivity() {
  local dns line
  info "自检：DNS / 认证服务器"
  dns="$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | tr '\n' ' ')"
  [ -n "${dns:-}" ] && info "  当前 DNS: $dns"
  if getent hosts auth.natapp.cn >/dev/null 2>&1; then
    ok "  解析 auth.natapp.cn 正常"
  else
    warn "  解析 auth.natapp.cn 失败 → 换 DNS：114.114.114.114 或 223.5.5.5"
  fi
  if command -v curl >/dev/null 2>&1; then
    if curl -s -m 8 -o /dev/null http://auth.natapp.cn 2>/dev/null; then
      ok "  auth.natapp.cn 可达"
    else
      warn "  auth.natapp.cn 8 秒内不可达 → 本机可能上不了外网 / DNS 被干扰 / 需要代理"
    fi
  fi
  case "${dns:-}" in
    *8.8.8.8*|*8.8.4.4*) warn "  检测到 Google DNS（国内经常超时），建议换成 114.114.114.114 或 223.5.5.5" ;;
  esac
  line="$(tail -n 30 "$LOG" 2>/dev/null | grep -a -E 'status=reconnecting|EROR|ERRO' | tail -n 3)"
  if [ -n "$line" ]; then
    info "  日志里最近 3 条异常："
    printf '%s\n' "$line" | sed 's/^/    /' >&"$OUT"
  fi
  info "  提示：同一个 authtoken 只能给一台机器用；要给多台机器，请在 natapp 控制台各自建隧道"
}

# 启动前先自检：网络/DNS 不通时起客户端只会把"正在工作的那台"顶掉又连不上
preflight_network() {
  command -v curl >/dev/null 2>&1 || { warn "没有 curl，跳过网络自检"; return 0; }
  local dns=0 http=0
  getent hosts auth.natapp.cn >/dev/null 2>&1 && dns=1
  curl -s -m 8 -o /dev/null http://auth.natapp.cn 2>/dev/null && http=1
  if [ "$dns" = 1 ] && [ "$http" = 1 ]; then
    ok "网络自检通过（auth.natapp.cn 可解析、可访问）"
    return 0
  fi
  fail "网络自检不通过：DNS 解析 $( [ "$dns" = 1 ] && echo ok || echo 失败 )，认证服务器 $( [ "$http" = 1 ] && echo 可达 || echo 不可达 )"
  info "这种状态下起客户端 = 连不上，还可能把另一台机器上正在用的同 token 客户端顶掉"
  diag_connectivity
  if [ "$FORCE" = 1 ]; then warn "按 --force 继续（不推荐）"; return 0; fi
  info "先修好 DNS/网络再跑；确实要硬来就加 --force"
  json_err "preflight network check failed"
  exit 1
}

# 停掉本机上"同一个 token"的旧客户端（只按 cmdline 里的 authtoken 精准匹配，不动别的隧道）
stop_local_clients() {
  local pid unit SUDOX
  for pid in $(pgrep -x natapp 2>/dev/null); do
    if grep -qa -- "-authtoken=$TOKEN" "/proc/$pid/cmdline" 2>/dev/null; then
      info "停掉本机已有的同 token 客户端（pid $pid）"
      kill "$pid" 2>/dev/null; sleep 1; kill -9 "$pid" 2>/dev/null
    fi
  done
  command -v systemctl >/dev/null 2>&1 || return 0
  unit="$(systemctl list-unit-files 2>/dev/null | grep -ioE '^natapp[^ ]*\.service' | head -n1)"
  [ -n "${unit:-}" ] || return 0
  if [ "$(id -u)" = 0 ] || sudo -n true 2>/dev/null; then
    SUDOX=""; [ "$(id -u)" != 0 ] && SUDOX="sudo"
    if $SUDOX systemctl stop "$unit" 2>/dev/null; then
      ok "已停止本机的 $unit（它会把客户端反复拉起来）"
    fi
  else
    warn "本机有 systemd 服务 $unit 在管 natapp，它会反复拉起客户端；请执行: sudo systemctl stop $unit"
  fi
}

# 到"旧机器"上把占用同一条隧道的客户端停掉（一个 token 同时只能一台机器用）
stop_remote_old() {
  info "接管旧客户端：ssh 到 $STOP_OLD 停掉占用同 token 的 natapp…"
  local script out
  script="$(cat <<'EOS'
left() {
  for p in $(pgrep -x natapp 2>/dev/null); do
    grep -qa -- "-authtoken=__TOKEN__" "/proc/$p/cmdline" 2>/dev/null && return 0
  done
  return 1
}
kill_matched() {
  for p in $(pgrep -x natapp 2>/dev/null); do
    grep -qa -- "-authtoken=__TOKEN__" "/proc/$p/cmdline" 2>/dev/null && kill "$p" 2>/dev/null
  done
}
kill9_matched() {
  for p in $(pgrep -x natapp 2>/dev/null); do
    grep -qa -- "-authtoken=__TOKEN__" "/proc/$p/cmdline" 2>/dev/null && kill -9 "$p" 2>/dev/null
  done
}
kill_matched
sleep 1
kill9_matched
if command -v crontab >/dev/null 2>&1; then
  crontab -l 2>/dev/null | grep -vF 'run-tunnel.sh' | crontab - 2>/dev/null || true
fi
if command -v systemctl >/dev/null 2>&1; then
  unit=$(systemctl list-unit-files 2>/dev/null | grep -ioE '^natapp[^ ]*\.service' | head -n1)
  [ -n "${unit:-}" ] && (systemctl --user stop "$unit" 2>/dev/null || true)
fi
sleep 1
if left; then echo STILL_RUNNING; else echo CLEAN; fi
EOS
)"
  script="${script//__TOKEN__/$TOKEN}"
  out="$(printf '%s\n' "$script" | ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$STOP_OLD" 'bash -s' 2>&1)"
  case "$out" in
    *CLEAN*) ok "旧机器上的客户端已停掉" ;;
    *STILL_RUNNING*) warn "旧机器上还有同 token 的 natapp 在跑（可能是 sudo 系统服务）：$out" ;;
    *) warn "连不上 $STOP_OLD 或它上面没有 natapp：$(printf '%s' "$out" | tail -n 2)" ;;
  esac
}

show_status() {
  local line fwd loc
  line="$(read_online 1)" || line=""
  if [ -z "$line" ]; then
    fail "日志里没有 online 记录（隧道没跑起来或从没成功过）"
    [ -x "$LAUNCHER" ] && info "启动: $LAUNCHER"
    json_err "no online record in log"
    exit 1
  fi
  fwd="$(plain_fwd "$(field "$line" forwarding)")"
  loc="$(field "$line" local)"
  ok "隧道在线"
  info "公网地址: $fwd"
  info "本地目标: $loc"
  case "$loc" in
    *":$SSH_PORT") ok "指向本机 $SSH_PORT，可以 SSH" ;;
    *) fail "本地目标不是 127.0.0.1:$SSH_PORT —— SSH 连不进去。
       去 https://natapp.cn/tunnel/lists 把这条 TCP 隧道的「本地端口」改成 $SSH_PORT，然后执行: $LAUNCHER" ;;
  esac
  if pgrep -x natapp >/dev/null 2>&1; then info "客户端进程: 运行中（$(pgrep -x natapp | tr '\n' ' ')）"; else warn "客户端进程: 没在跑 → $LAUNCHER"; fi
  if [ "$JSON" = 1 ]; then
    json_emit "$(printf '{"status":"online","forwarding":"%s","local":"%s","ssh_port":%s,"ssh_command":"ssh -p %s %s@%s"}' \
      "$fwd" "$loc" "$SSH_PORT" "${fwd##*:}" "$(whoami)" "${fwd%:*}")"
  fi
}

# ================================================================ 模式 ----
case "$MODE" in
  status) show_status; exit 0 ;;
  restart)
    [ -x "$LAUNCHER" ] || die "还没安装（找不到 $LAUNCHER），先跑一次 --token <token>"
    info "重启隧道…"; "$LAUNCHER" >&"$OUT"
    sleep 8; show_status; exit 0 ;;
  uninstall)
    info "停止隧道…"
    [ -f "$PIDF" ] && kill "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null
    pkill -x natapp 2>/dev/null
    sleep 1
    if command -v crontab >/dev/null 2>&1; then
      ( crontab -l 2>/dev/null | grep -vF "$LAUNCHER" ) | crontab - 2>/dev/null
      ok "已移除 crontab 自启"
    fi
    ok "隧道已停止（$DIR 里的文件保留，清干净: rm -rf $DIR）"
    exit 0 ;;
esac

# ---- 1. 参数与前置检查 ----
[ -n "$TOKEN" ] || die "缺少 --token（TCP 隧道的 authtoken，16 位）。获取: https://natapp.cn/tunnel/lists"
printf '%s' "$TOKEN" | grep -Eq '^[A-Za-z0-9]{16}$' || die "authtoken 格式不对：应为 16 位字母数字（当前 ${#TOKEN} 位）"
case "$SSH_PORT" in (''|*[!0-9]*) die "--ssh-port 必须是数字" ;; esac
[ -d "$DIR/.git" ] && die "$DIR 是个 git 仓库，换目录: NATAPP_INSTALL_DIR=~/natapp-svc bash $0 …"

info "安装目录: $DIR"
info "sshd 端口: $SSH_PORT"

# ---- 2. sshd 在不在 ----
if (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) | grep -Eq "[:.]${SSH_PORT}[[:space:]]"; then
  ok "本机 $SSH_PORT 端口在监听"
else
  fail "本机 $SSH_PORT 端口没在监听 —— 隧道会把公网请求转到一个死端口"
  info "Debian/Ubuntu/树莓派: sudo apt-get install -y openssh-server && sudo systemctl enable --now ssh"
  info "Arch:               sudo pacman -S --needed openssh && sudo systemctl enable --now sshd"
  json_err "sshd not listening on port $SSH_PORT"
  exit 1
fi

# ---- 3. 装客户端 ----
mkdir -p "$DIR"
if [ -x "$DIR/natapp" ]; then
  ok "客户端已存在: $("$DIR/natapp" version 2>/dev/null | tail -n 1)"
else
  command -v curl >/dev/null 2>&1 || die "需要 curl（apt-get install -y curl）"
  info "下载并安装 natapp 客户端…"
  tmp="$(mktemp)"
  curl -fsSL "https://natapp.cn/get.sh?authtoken=$TOKEN" -o "$tmp" || { rm -f "$tmp"; die "下载 get.sh 失败（检查网络/代理）"; }
  sh "$tmp" >/dev/null 2>&1 || warn "安装脚本返回非 0，继续检查结果"
  rm -f "$tmp"
  if [ ! -x "$DIR/natapp" ] && [ -x "$HOME/natapp/natapp" ] && [ "$HOME/natapp" != "$DIR" ]; then
    cp -f "$HOME/natapp/natapp" "$DIR/natapp" && chmod +x "$DIR/natapp"
  fi
  [ -x "$DIR/natapp" ] || die "安装失败：$DIR/natapp 不存在"
  ok "已安装: $("$DIR/natapp" version 2>/dev/null | tail -n 1)"
fi

# ---- 4. 生成 run-tunnel.sh / status.sh ----
cat > "$LAUNCHER" <<EOF
#!/bin/bash
# 由 install.sh 生成：启动/重启 natapp 隧道
# 转发到哪个本地端口由 natapp 控制台里该隧道的配置决定（应为 127.0.0.1:$SSH_PORT）
set -u
export PATH=/usr/local/bin:/usr/bin:/bin:${PATH}
TOKEN="$TOKEN"
DIR="$DIR"
LOG="\$DIR/natapp.log"
PIDF="\$DIR/natapp.pid"
cd "\$DIR" || { echo "找不到 \$DIR" >&2; exit 1; }
if [ -f "\$PIDF" ]; then
  OLD="\$(cat "\$PIDF" 2>/dev/null)"
  if [ -n "\${OLD:-}" ] && kill -0 "\$OLD" 2>/dev/null; then
    kill "\$OLD" 2>/dev/null
    n=0
    while kill -0 "\$OLD" 2>/dev/null && [ "\$n" -lt 50 ]; do sleep 0.2; n=\$((n+1)); done
    kill -9 "\$OLD" 2>/dev/null
  fi
fi
# 等远程端口释放，避免 tcp_port_in_use
sleep 2
if [ -f "\$LOG" ] && [ "\$(wc -c <"\$LOG" 2>/dev/null || echo 0)" -gt 2097152 ]; then mv -f "\$LOG" "\$LOG.1"; fi
nohup ./natapp -authtoken="\$TOKEN" -log=stdout </dev/null >>"\$LOG" 2>&1 &
echo \$! >"\$PIDF"
echo "已启动 natapp pid=\$!，日志: \$LOG"
EOF
chmod +x "$LAUNCHER"

cat > "$STATUS_SH" <<EOF
#!/bin/bash
# 由 install.sh 生成：打印当前隧道状态
LOG="$LOG"
SSH_PORT=$SSH_PORT
[ -f "\$LOG" ] || { echo "还没有日志 \$LOG"; exit 1; }
echo "== 进程 =="
pgrep -a -x natapp 2>/dev/null || echo "  没在跑"
echo "== 最近一条 online =="
LINE="\$(grep -a 'status=online' "\$LOG" 2>/dev/null | tail -n 1)"
[ -n "\$LINE" ] && echo "  \$LINE" || echo "  没有"
echo "== 关键字段 =="
FWD="\$(printf '%s\n' "\$LINE" | sed -n 's/.*forwarding=\([^ ]*\).*/\1/p')"
LOC="\$(printf '%s\n' "\$LINE" | sed -n 's/.*local=\([^ ]*\).*/\1/p')"
echo "  公网地址: \${FWD#tcp://}"
echo "  本地目标: \$LOC"
case "\$LOC" in
  *":\$SSH_PORT") echo "  [ok] 指向本机 \$SSH_PORT，可以 SSH" ;;
  "") : ;;
  *) echo "  [!] 不是 127.0.0.1:\$SSH_PORT —— 去 https://natapp.cn/tunnel/lists 改隧道的「本地端口」，再跑 $LAUNCHER" ;;
esac
EOF
chmod +x "$STATUS_SH"
ok "已生成 $LAUNCHER / $STATUS_SH"

# ---- 4.5 自检 + 接管旧客户端 ----
preflight_network
[ -n "$STOP_OLD" ] && stop_remote_old
stop_local_clients

# ---- 5. 启动 + 等 online（可重试）----
ONLINE=""
retry=1
while :; do
  info "启动隧道并等待 online…（第 $retry 次）"
  [ -f "$LOG" ] || : > "$LOG"
  start_line=$(( $(wc -l < "$LOG" 2>/dev/null || echo 0) + 1 ))
  "$LAUNCHER" >&"$OUT"
  rc=1; reason=""; errline=""
  i=0
  while [ "$i" -lt "$WAIT" ]; do
    ONLINE="$(read_online "$start_line")" || ONLINE=""
    [ -n "$ONLINE" ] && { rc=0; break; }
    errline="$(read_error "$start_line")" || errline=""
    if [ -n "$errline" ]; then
      reason="$(field "$errline" reason)"
      case "$reason" in
        already_registered|tcp_port_in_use|udp_port_in_use) rc=2 ;;
        *) rc=3 ;;
      esac
      break
    fi
    if [ "$i" -gt 0 ] && [ $((i % 10)) -eq 0 ]; then
      info "  ${i}/${WAIT} 秒…（$(tail -n 1 "$LOG" 2>/dev/null | grep -a -o 'status=[a-z]*' | tail -n 1)）"
    fi
    sleep 1; i=$((i + 1))
  done

  [ "$rc" = 0 ] && break
  if [ "$rc" = 2 ] && [ "$retry" -lt 4 ]; then
    warn "远程端口还没释放（$reason），5 秒后重试"
    pkill -x natapp 2>/dev/null
    sleep 5
    retry=$((retry + 1))
    continue
  fi
  if [ "$rc" = 3 ] || [ "$rc" = 2 ]; then
    fail "隧道报错: ${reason:-unknown}"
    explain_error "$reason"
    json_err "tunnel error: ${reason:-unknown}"
    exit 1
  fi
  fail "${WAIT} 秒内没等到 online（日志: tail -n 50 $LOG）"
  diag_connectivity
  json_err "timeout waiting for online"
  exit 1
done

FWD="$(plain_fwd "$(field "$ONLINE" forwarding)")"
LOCAL="$(field "$ONLINE" local)"
ok "online: $FWD  ->  $LOCAL"

# ---- 6. 校验 local 端口 ----
case "$LOCAL" in
  *":$SSH_PORT") ok "隧道确实指向 127.0.0.1:$SSH_PORT" ;;
  *)
    fail "隧道的「本地端口」不是 $SSH_PORT（现在是 $LOCAL），SSH 连不进去"
    info "去 https://natapp.cn/tunnel/lists → 找到这条 TCP 隧道 → 编辑 → 本地端口改成 $SSH_PORT → 保存"
    info "然后执行: $LAUNCHER （改控制台配置后必须重启客户端才生效）"
    json_err "tunnel local port is $LOCAL, expected :$SSH_PORT"
    exit 1 ;;
esac

# ---- 7. 开机自启（默认关，--autostart 才开）----
if [ "$AUTOSTART" = 1 ]; then
  if command -v crontab >/dev/null 2>&1; then
    if ( crontab -l 2>/dev/null | grep -vF "$LAUNCHER" ; echo "@reboot $LAUNCHER" ) | crontab - 2>/dev/null; then
      ok "已设置开机自启（crontab @reboot，不需要 sudo）"
    else
      warn "写 crontab 失败，手动加这一行: @reboot $LAUNCHER"
    fi
  else
    warn "没有 crontab，跳过自启；可用 systemd 管理 $LAUNCHER"
  fi
else
  # 默认不自启；之前装过的话顺手清掉，保证"关掉"是真的关掉
  if command -v crontab >/dev/null 2>&1; then
    ( crontab -l 2>/dev/null | grep -vF "$LAUNCHER" ) | crontab - 2>/dev/null || true
    if crontab -l 2>/dev/null | grep -qF "$LAUNCHER"; then
      warn "清理 crontab 失败，手动删掉含 $LAUNCHER 的那行"
    else
      ok "未开启开机自启（默认；crontab 里没有 $LAUNCHER）"
    fi
  else
    info "未开启开机自启（默认行为；要开加 --autostart）"
  fi
fi

# ---- 8. 可选加固 ----
if [ "$HARDEN" = 1 ]; then
  if [ "$(id -u)" = 0 ] || sudo -n true 2>/dev/null; then
    SUDO=""; [ "$(id -u)" != 0 ] && SUDO="sudo"
    $SUDO sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config \
      && ( $SUDO systemctl restart ssh 2>/dev/null || $SUDO systemctl restart sshd 2>/dev/null ) \
      && ok "已关闭密码登录（只允许密钥）" || warn "加固失败，手动检查 /etc/ssh/sshd_config"
  else
    warn "关密码登录需要 sudo 密码，这里无法自动化。手动执行："
    info "  sudo sed -i 's/^#\\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config && sudo systemctl restart ssh"
  fi
fi

# ---- 9. 收尾 ----
printf '%s' "STATE_TOKEN=$TOKEN
STATE_SSH_PORT=$SSH_PORT
" > "$STATE"
chmod 600 "$STATE"

SSH_CMD="ssh -p ${FWD##*:} $(whoami)@${FWD%:*}"
cat > "$DIR/client-info.txt" <<EOF
公网地址: $FWD
本地目标: $LOCAL
登录命令: $SSH_CMD
生成时间: $(date '+%Y-%m-%d %H:%M:%S')
EOF

if [ "$JSON" = 1 ]; then
  json_emit "$(printf '{"status":"online","forwarding":"%s","local":"%s","ssh_port":%s,"ssh_command":"%s","launcher":"%s"}' \
    "$FWD" "$LOCAL" "$SSH_PORT" "$SSH_CMD" "$LAUNCHER")"
  exit 0
fi

echo
ok "装好了，隧道在线"
echo "  公网地址: $FWD"
echo "  本地目标: $LOCAL"
echo "  另一端执行: $SSH_CMD"
echo "  Windows 客户端: .\\ssh-nj.cmd $FWD -User $(whoami)"
echo
info "以后常用: $STATUS_SH 看地址 / $LAUNCHER 重启隧道"
warn "这个 SSH 端口现在对全网可见，务必用密钥登录；建议在 natapp 控制台开「访问令牌 / IP 白名单」"
