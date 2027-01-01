#!/usr/bin/env bash
# mhminer 安装 / 更新 / 卸载（Linux，systemd 系统服务）。
#
# 用法：
#   sudo ./scripts/install-linux.sh [--scope auto|system] [--source auto|local|remote] [--base <url>] [--bin <file>] [--dir <dir>] [--mode server|client] [--open-all-tcp|--no-open-all-tcp] [--dry-run]
#   sudo ./scripts/install-linux.sh --scope system --source local
#   sudo ./scripts/install-linux.sh                    # 无参数 → 交互向导
#   sudo ./scripts/install-linux.sh --interactive      # 强制向导
#   sudo ./scripts/install-linux.sh --yes              # 全部默认值，无提示
#   sudo ./scripts/install-linux.sh --uninstall
#
# 执行前提：Linux + systemd + root/sudo；远程源可选 curl 或 wget。
# 输入参数：--scope auto|system（user 会被拒绝）、--bin <文件>、--dir <安装目录>、--mode server|client、--source、--base、--open-all-tcp|--no-open-all-tcp、--dry-run、--uninstall、--interactive|-i、--yes|-y、-h|--help。
#   --dir 同时决定数据文件位置；本脚本没有独立的数据目录参数。
# 输出：安装目录中的程序、服务定义、状态与日志提示。
# 权限与副作用：仅以 root 写入系统服务目录并设置开机自启；默认放行全部 TCP 入站端口（--no-open-all-tcp 可关闭），卸载不回滚防火墙规则；非 root 或非 system 权限直接退出。
# 平台差异：适用于 systemd 的 Linux（已在 CentOS / Debian / Ubuntu 及派生发行版适配；
#   防火墙按 ufw → firewalld → nftables → iptables/ip6tables 自动选择）；
#   路径含空格不受支持。架构按 uname -m 选择，其它架构按 amd64 处理。
# 失败与回滚：失败处即停止，已复制的文件或已启用的服务不会自动恢复。
# 幂等性：重装会覆盖程序和服务定义；重复卸载会跳过不存在的服务，并保留数据与已安装程序。
# 卸载残留：--uninstall 只移除服务定义与开机启用，不删除安装目录与数据。
# 安全边界：远程包按清单 sha256 校验，不匹配不安装；本地文件若无同目录清单则提示未校验哈希。
#   本脚本不校验签名；凭据查询命令仅打印给用户。
set -euo pipefail

# 记录是否显式给过参数；默认进向导，--yes 用于自动化。
HAD_ARGS=$#
INTERACTIVE=0
YES=0

# 默认安装与数据都在 /root 下；UNIT_DIR 是 systemd 系统单元的标准搜索目录。
BIN=""
SCOPE="auto"
EFFECTIVE_SCOPE="system"
DIR_SET=0
DIR="/root/mhminer"
DATA="/root/mhminer/mhdata"
MODE="server"
UNIT_DIR="/etc/systemd/system"
UNIT="mhminer.service"
UNIT_TARGET="multi-user.target"
UNINSTALL=0
# 安装源与发布基址。
SOURCE_MODE="auto"
BASE="${MHMINER_INSTALL_BASE:-https://raw.githubusercontent.com/viponedream/mhminer/main/dist}"
BASE="${BASE%/}"
DRY_RUN=0
# 防火墙：默认放行全部 TCP 入站端口，--no-open-all-tcp 可关闭自动配置。
OPEN_ALL_TCP=1
# 本地源基准取脚本所在目录：sudo 从任意 CWD 调用也能找到用户放在脚本旁的二进制。
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLATFORM="linux-amd64"
case "$(uname -m)" in
  aarch64|arm64) PLATFORM="linux-arm64" ;;
  x86_64|amd64) ;;
  *) echo "未知架构 $(uname -m)，按 linux-amd64 处理" >&2 ;;
esac

usage() {
  sed -n '2,22p' "$0"
}

# 手写参数循环只支持上方列出的开关；带值参数直接取下一项，缺失值会由 set -u 触发非零退出。
while [ $# -gt 0 ]; do
  case "$1" in
    # --bin 只记录路径，稍后再验证；使用相对路径时的解释基准是调用脚本时的工作目录。
    --bin) BIN="$2"; shift 2 ;;
    # --dir 必须同步重算 DATA，否则会出现安装目录改变但数据库仍指向默认目录的意外行为。
    --dir) DIR="$2"; DATA="$2/mhdata"; DIR_SET=1; shift 2 ;;
    --scope) SCOPE="$2"; shift 2 ;;
    # 形态到下一步才校验；参数顺序不影响最终选定的模式。
    --mode) MODE="$2"; shift 2 ;;
    --source) SOURCE_MODE="$2"; shift 2 ;;
    --base) BASE="${2%/}"; shift 2 ;;
    --open-all-tcp) OPEN_ALL_TCP=1; shift ;;
    --no-open-all-tcp) OPEN_ALL_TCP=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --interactive|-i) INTERACTIVE=1; shift ;;
    --yes|-y) YES=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done


# ---- 交互向导（默认触发；所有函数对 bash 3.2 也安全） ----
# 输入优先取控制终端，读不到时回退标准输入；--yes 可跳过向导。
read_answer() {
  local ans=""
  if [ -r /dev/tty ]; then
    IFS= read -r ans < /dev/tty 2>/dev/null || true
  else
    IFS= read -r ans 2>/dev/null || true
  fi
  printf '%s' "$ans"
}
prompt() {
  local label="$1" def="${2:-}" ans=""
  if [ -n "$def" ]; then
    printf '%s [%s]: ' "$label" "$def" >&2
  else
    printf '%s: ' "$label" >&2
  fi
  ans="$(read_answer)"
  if [ -z "$ans" ]; then printf '%s' "$def"; else printf '%s' "$ans"; fi
}

choose() {
  local label="$1" def="$2" ans ans_lc display def_display item text value i
  shift 2
  display=""
  def_display="$def"
  i=1
  for item in "$@"; do
    text="${item%%:*}"
    value="${item#*:}"
    [ -n "$display" ] && display="$display | "
    display="$display$i:$text"
    [ "$value" = "$def" ] && def_display="$i:$text"
    i=$((i + 1))
  done
  while :; do
    ans="$(prompt "$label ($display)" "$def_display")"
    case "$ans" in "$def_display") printf '%s' "$def"; return 0 ;; esac
    ans_lc="$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')"
    case "$ans_lc" in
      ''|*[!0-9]*) ;;
      *) i=1; for item in "$@"; do
           if [ "$ans_lc" = "$i" ]; then printf '%s' "${item#*:}"; return 0; fi
           i=$((i + 1))
         done ;;
    esac
    case "$ans_lc" in *:*) ans_lc="${ans_lc#*:}" ;; esac
    for item in "$@"; do
      text="${item%%:*}"
      value="${item#*:}"
      if [ "$ans_lc" = "$text" ] || [ "$ans_lc" = "$value" ]; then
        printf '%s' "$value"; return 0
      fi
    done
    echo "请输入数字 1-$#、中文或英文名称：$display" >&2
  done
}

confirm() {
  local label="$1" def="$2" ans
  case "$def" in y|yes) def="yes" ;; *) def="no" ;; esac
  ans="$(choose "$label" "$def" "是:yes" "否:no")"
  [ "$ans" = "yes" ]
}

# 卸载时从已装服务定义反推安装目录；未安装过时沿用默认目录，不修改任何文件。
installed_exe_dir() {
  local unit="$UNIT_DIR/$UNIT" exe=""
  [ -f "$unit" ] || return 0
  exe="$(sed -n 's/^[[:space:]]*ExecStart=\([^[:space:]]*\).*/\1/p' "$unit" 2>/dev/null | head -1)"
  if [ -n "$exe" ] && [ -d "$(dirname "$exe")" ]; then
    dirname "$exe"
  fi
  return 0
}

run_wizard() {
  local act def_dir ans
  echo "== mhminer 安装向导（仅 system 权限，需 root）== " >&2
  act="$(choose "操作" "install" "安装:install" "更新:update" "卸载:uninstall")"
  if [ "$act" = "uninstall" ]; then
    UNINSTALL=1
    SCOPE="system"
    SOURCE_MODE="auto"
  else
    SCOPE="system"
    # DEV-377：源策略固定 auto，向导不再询问。
    SOURCE_MODE="auto"

    def_dir="/root/mhminer"
    ans="$(prompt "安装目录" "$def_dir")"
    if [ -n "$ans" ]; then DIR="$ans"; DATA="$ans/mhdata"; DIR_SET=1; fi
    # 运行形态只在安装时询问，更新时沿用已有形态。
    if [ "$act" = "install" ]; then
      MODE="$(choose "运行形态" "server" "服务端:server" "矿场端:client")"
    fi
  fi

  # 卸载时从已装服务定义反推安装目录。
  if [ "$act" = "uninstall" ]; then
    local detected
    detected="$(installed_exe_dir 2>/dev/null || true)"
    if [ -n "$detected" ]; then DIR="$detected"; DATA="$detected/mhdata"; DIR_SET=1; fi
  fi

  echo "配置: 操作=$act 权限=system 源=$SOURCE_MODE 目录=$DIR 形态=$MODE 防火墙=$([ "$OPEN_ALL_TCP" = "1" ] && echo '放行全部TCP' || echo '不改')" >&2
  if ! confirm "按以上配置继续" "y"; then
    echo "已取消" >&2
    exit 0
  fi
}

# 默认进入交互向导；
# --yes 显式免交互（CI/自动化出口），显式参数仍保持脚本化调用不打扰。
if [ "$YES" -eq 0 ] && { [ "$INTERACTIVE" = "1" ] || [ "$HAD_ARGS" -eq 0 ]; }; then
  run_wizard
fi

# 只允许三种源策略；拼错时早失败，不静默退化到别的策略。
case "$SOURCE_MODE" in
  auto|local|remote) ;;
  *) echo "--source 只能是 auto、local 或 remote（收到: $SOURCE_MODE）" >&2; exit 2 ;;
esac

# 仅 system 权限开机自启。user 显式拒绝；auto 固定 system；非 root 拒绝。
case "$SCOPE" in
  auto|system) ;;
  user) echo "错误: 仅支持 system 权限开机自启；--scope user（登录自启）已停用" >&2; exit 2 ;;
  *) echo "--scope 只能是 auto 或 system（收到: $SCOPE）" >&2; exit 2 ;;
esac
EFFECTIVE_SCOPE="system"
if [ "$(id -u)" != "0" ]; then
  echo "错误: 仅支持 system 权限开机自启，请用 sudo/root 运行（--scope user 已停用）" >&2
  exit 1
fi
# 发行版识别：仅用于安装日志与排障，不作为安装门槛；其它 systemd 发行版同样可运行。
# 覆盖 CentOS/RHEL 系（firewalld）与 Debian/Ubuntu 系（ufw / nftables / iptables）。
detect_os() {
  local id="" ver="" pretty=""
  if [ -r /etc/os-release ]; then
    id="$(sed -n 's/^ID=//p' /etc/os-release | head -n 1 | tr -d '"')"
    ver="$(sed -n 's/^VERSION_ID=//p' /etc/os-release | head -n 1 | tr -d '"')"
    pretty="$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | head -n 1 | tr -d '"')"
  elif [ -r /etc/redhat-release ]; then
    id="centos"
    pretty="$(cat /etc/redhat-release)"
  fi
  # 老版 os-release 可能缺 ID 字段，回退 redhat-release 识别 RHEL 系。
  if [ -z "$id" ] && [ -r /etc/redhat-release ]; then
    id="centos"
    [ -z "$pretty" ] && pretty="$(cat /etc/redhat-release)"
  fi
  case "$id" in
    centos|rhel|almalinux|rocky|fedora|ol) OS_FAMILY="rhel" ;;
    debian|ubuntu|linuxmint|pop|raspbian|kali) OS_FAMILY="debian" ;;
    *) OS_FAMILY="other" ;;
  esac
  OS_ID="${id:-unknown}"
  OS_PRETTY="${pretty:-${id:-unknown}${ver:+ $ver}}"
}
echo "安装权限: $EFFECTIVE_SCOPE"
detect_os
echo "操作系统: $OS_PRETTY ($OS_ID / $OS_FAMILY)"

# 只允许两种启动形态；server 不附加参数，client 在 ExecStart 尾部追加 -c。
case "$MODE" in
  server) MODE_ARGS="" ;;
  client) MODE_ARGS=" -c" ;;
  *) echo "--mode 只能是 server 或 client（收到: $MODE）" >&2; exit 2 ;;
esac

# 仅 system 权限：固定走系统总线。
systemctl_ctl() {
  systemctl "$@"
}

# 放行全部 TCP 入站端口：只新增放行规则，不删除/清空用户已有规则。
# 按发行版常见配置依次适配 ufw(Debian/Ubuntu) → firewalld(CentOS/RHEL) →
# nftables(新版最小安装) → iptables/ip6tables(传统/兼容层)；只告警不阻断安装。
# 云厂商安全组/上游防火墙不在本机可控范围。
open_all_tcp() {
  local done=0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    if ufw allow proto tcp from any to any >/dev/null 2>&1; then
      echo "防火墙: ufw 已放行全部 TCP 入站端口（幂等，重复执行不会重复加规则）"
      done=1
    else
      echo "警告: ufw 放行全部 TCP 失败，请手工执行: ufw allow proto tcp from any to any" >&2
    fi
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    if firewall-cmd --permanent --add-port=1-65535/tcp >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1; then
      echo "防火墙: firewalld 已放行全部 TCP 入站端口 (1-65535/tcp)"
      done=1
    else
      echo "警告: firewalld 放行全部 TCP 失败，请手工执行: firewall-cmd --permanent --add-port=1-65535/tcp && firewall-cmd --reload" >&2
    fi
  elif command -v nft >/dev/null 2>&1; then
    # 有 inet filter input 就插到链首（避免链尾 drop 抢先）；否则建独立 base chain。
    if nft list chain inet filter input >/dev/null 2>&1; then
      if nft list chain inet filter input 2>/dev/null | grep -Eq 'tcp[[:space:]]+accept'; then
        echo "防火墙: nftables (inet filter input) 已放行全部 TCP 入站端口"
        done=1
      elif nft insert rule inet filter input tcp accept >/dev/null 2>&1; then
        echo "防火墙: nftables (inet filter input) 已放行全部 TCP 入站端口"
        done=1
      else
        echo "警告: nftables 插入放行规则失败（需 root/CAP_NET_ADMIN）" >&2
      fi
    else
      if ! nft list chain inet filter mhminer_tcp >/dev/null 2>&1; then
        nft add chain inet filter mhminer_tcp '{ type filter hook input priority 0; policy accept; }' >/dev/null 2>&1 || true
      fi
      if nft list chain inet filter mhminer_tcp 2>/dev/null | grep -Eq 'tcp[[:space:]]+accept'; then
        echo "防火墙: nftables (inet filter mhminer_tcp) 已放行全部 TCP 入站端口"
        done=1
      elif nft add rule inet filter mhminer_tcp tcp accept >/dev/null 2>&1; then
        echo "防火墙: nftables (inet filter mhminer_tcp) 已放行全部 TCP 入站端口"
        done=1
      else
        echo "警告: nftables 放行全部 TCP 失败（可能缺少 inet filter 表或权限不足）" >&2
      fi
    fi
  else
    if command -v iptables >/dev/null 2>&1; then
      if iptables -C INPUT -p tcp -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT -p tcp -j ACCEPT >/dev/null 2>&1; then
        echo "防火墙: iptables 已放行全部 TCP 入站端口"
        done=1
      else
        echo "警告: iptables 放行全部 TCP 失败（需 root/CAP_NET_ADMIN）" >&2
      fi
    fi
    if command -v ip6tables >/dev/null 2>&1; then
      if ip6tables -C INPUT -p tcp -j ACCEPT >/dev/null 2>&1 || ip6tables -I INPUT -p tcp -j ACCEPT >/dev/null 2>&1; then
        echo "防火墙: ip6tables 已放行全部 TCP 入站端口"
        done=1
      else
        echo "警告: ip6tables 放行全部 TCP 失败（可忽略，如未启用 IPv6）" >&2
      fi
    fi
  fi
  if [ "$done" -eq 0 ]; then
    echo "警告: 未检测到可自动配置的本机防火墙，若外部仍无法访问请检查云厂商安全组/上游防火墙" >&2
  fi
}

# 版本不更高而跳过二进制替换时也要确认开机自启；install/update 正常路径复用同一函数。
ensure_unit() {
  TEMPLATE="$(dirname "$0")/$UNIT"
  if [ "$DIR" = "/root/mhminer" ] && [ "$MODE" = "server" ] && [ -f "$TEMPLATE" ]; then
    install -m 0644 "$TEMPLATE" "$UNIT_DIR/$UNIT"
    echo "unit 来源: $TEMPLATE"
  else
    cat > "$UNIT_DIR/$UNIT" <<EOF
[Unit]
Description=mhminer 矿池代理
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$DIR
# 按所选形态设置启动参数
ExecStart=$DIR/mhminer$MODE_ARGS
Restart=on-failure
RestartSec=5
# 连接数上限
LimitNOFILE=65536
# 退出时留出排空时间；到期后系统可强制结束进程。
KillSignal=SIGTERM
TimeoutStopSec=30

[Install]
WantedBy=$UNIT_TARGET
EOF
  fi
  systemctl_ctl daemon-reload
  systemctl_ctl enable --now "$UNIT"
  if ! systemctl_ctl is-enabled "$UNIT" >/dev/null 2>&1; then
    echo "警告: $UNIT 未处于 enabled，开机自启未恢复" >&2
    return 1
  fi
  echo "开机自启: 已确认 $UNIT enabled 并运行"
  # 安装/更新（含版本跳过分支）统一确保 TCP 端口放行，避免「装好了却打不开」。
  if [ "$OPEN_ALL_TCP" = "1" ]; then
    open_all_tcp
  fi
}

if [ "$UNINSTALL" = "1" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "dry-run: 将停止服务、取消开机自启并移除 $UNIT_DIR/$UNIT（保留 $DIR 与 $DATA）"
    exit 0
  fi
  # 仅 system 权限：停止并取消开机启用；总线不可用时错误被吞掉，后续仍按 exe 路径兜底。
  systemctl_ctl disable --now "$UNIT" 2>/dev/null || true
  # 等 systemd 真正停完，最多 10s；仍 active 就报错退出，不留"卸载了还在跑"。
  state="$(systemctl_ctl is-active "$UNIT" 2>/dev/null || true)"
  i=0
  while [ "$state" = "active" ] && [ "$i" -lt 40 ]; do
    sleep 0.25
    i=$((i + 1))
    state="$(systemctl_ctl is-active "$UNIT" 2>/dev/null || true)"
  done
  # 兜底：只结束安装目录下这一份 exe，避免误杀手工启动的同名程序。
  target="$(readlink -f "$DIR/mhminer" 2>/dev/null || printf '%s\n' "$DIR/mhminer")"
  for proc in /proc/[0-9]*; do
    pid="${proc##*/}"
    exe="$(readlink "$proc/exe" 2>/dev/null || true)"
    case "$exe" in
      "$target"|"$target (deleted)") kill "$pid" 2>/dev/null || true ;;
    esac
  done
  sleep 0.5
  state="$(systemctl_ctl is-active "$UNIT" 2>/dev/null || true)"
  # 只删除服务定义，不删除安装目录、二进制或数据库；rm -f 让重复卸载保持幂等。
  rm -f "$UNIT_DIR/$UNIT"
  # 重新加载对应权限的 systemd 配置；失败只报告被抑制，脚本仍以成功退出。
  systemctl_ctl daemon-reload || true
  echo "后台已停止、开机自启已取消，已移除 $UNIT（数据目录 $DATA 保留：卸载程序不等于销毁配置与凭据；防火墙已放行的 TCP 规则亦保留）"
  if [ "$state" = "active" ]; then
    echo "警告: $UNIT 仍报告 active，请手工检查" >&2
    exit 1
  fi
  exit 0
fi

# ---- 版本比较与双源解析（各安装脚本自包含，便于单文件分发） ----

# 把 vX.Y.Z-<12位戳> 拆成四个可比较的整数；缺字段按 0，非数字戳也按 0。
version_parts() {
  local v="${1#v}" core stamp rest maj min pat
  core="${v%%-*}"
  if [ "$core" = "$v" ]; then stamp="0"; else stamp="${v#*-}"; fi
  case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
  rest="$core"
  maj="${rest%%.*}"
  if [ "$maj" = "$rest" ]; then rest=""; else rest="${rest#*.}"; fi
  min="${rest%%.*}"
  if [ "$min" = "$rest" ]; then rest=""; else rest="${rest#*.}"; fi
  pat="$rest"
  case "$maj" in ''|*[!0-9]*) maj=0 ;; esac
  case "$min" in ''|*[!0-9]*) min=0 ;; esac
  case "$pat" in ''|*[!0-9]*) pat=0 ;; esac
  printf '%d %d %d %d\n' "$((10#$maj))" "$((10#$min))" "$((10#$pat))" "$((10#$stamp))"
}

version_gt() {
  local a1 a2 a3 a4 b1 b2 b3 b4
  read -r a1 a2 a3 a4 <<<"$(version_parts "$1")"
  read -r b1 b2 b3 b4 <<<"$(version_parts "$2")"
  [ "$a1" -gt "$b1" ] && return 0
  [ "$a1" -lt "$b1" ] && return 1
  [ "$a2" -gt "$b2" ] && return 0
  [ "$a2" -lt "$b2" ] && return 1
  [ "$a3" -gt "$b3" ] && return 0
  [ "$a3" -lt "$b3" ] && return 1
  [ "$a4" -gt "$b4" ]
}

# 资产名 mhminer-linux-amd64-v0.1.0-202612030111 → v0.1.0-202612030111；无戳文件算最低版本。
version_from_name() {
  local n
  n="$(basename "$1")"
  case "$n" in
    *-v*) printf 'v%s\n' "${n#*-v}" ;;
    *) printf 'v0.0.0-0\n' ;;
  esac
}

# 脚本目录内按平台取版本最高的二进制；返回 "<路径>|<版本>"。
# 读取已安装/运行中二进制的版本；不可执行或无版本输出时按最低版本处理。
installed_version() {
  local exe="$1" out tok
  if [ ! -x "$exe" ]; then printf "v0.0.0-0\n"; return 0; fi
  out="$("$exe" version 2>/dev/null || true)"
  for tok in $out; do
    case "$tok" in
      v[0-9]*.[0-9]*.[0-9]*-*) printf "%s\n" "$tok"; return 0 ;;
    esac
  done
  printf "v0.0.0-0\n"
}

find_local_bin() {
  local best="" best_ver="v0.0.0-0" c ver
  for c in "$SCRIPT_DIR"/mhminer-"$PLATFORM"-v* "$SCRIPT_DIR"/mhminer-"$PLATFORM"; do
    [ -f "$c" ] || continue
    ver="$(version_from_name "$c")"
    if [ -z "$best" ] || version_gt "$ver" "$best_ver"; then
      best="$c"; best_ver="$ver"
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s|%s' "$best" "$best_ver"
}

# 拉远程 manifest.json：curl 优先、wget 回退；连接 5s / 总 30s / 重试 2 次。
fetch_manifest() {
  local dest="$1" url="$BASE/manifest.json"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 5 --max-time 30 --retry 2 -o "$dest" "$url" && return 0
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -q -T 30 -O "$dest" "$url" && return 0
  fi
  return 1
}

# 从 pretty JSON 中取指定平台资产块，输出 "<资产名>|<版本>|<sha256>"。
# mkmanifest 输出固定为两空格缩进、每资产一段；解析失败即视为该源不可用。
parse_asset() {
  local file="$1" key="$2" block name sha ver
  block="$(sed -n "/\"$key\"[[:space:]]*:/,/}/p" "$file" | head -n 8)"
  name="$(printf '%s\n' "$block" | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  sha="$(printf '%s\n' "$block" | sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  [ -n "$name" ] && [ -n "$sha" ] || return 1
  ver="$(version_from_name "$name")"
  printf '%s|%s|%s' "$name" "$ver" "$sha"
}

download_asset() {
  local name="$1" dest="$2" url="$BASE/$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 5 --max-time 180 --retry 2 -o "$dest" "$url" && return 0
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -q -T 180 -O "$dest" "$url" && return 0
  fi
  return 1
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    return 1
  fi
}

TMP_MANIFEST="$(mktemp "${TMPDIR:-/tmp}/mhminer-manifest.XXXXXX")"
TMP_ASSET="$(mktemp "${TMPDIR:-/tmp}/mhminer-asset.XXXXXX")"
cleanup() {
  [ -f "$TMP_MANIFEST" ] && rm -f "$TMP_MANIFEST"
  [ -f "$TMP_ASSET" ] && rm -f "$TMP_ASSET"
  return 0
}
trap cleanup EXIT

# 已安装版本提前读取（本地 exe 的 version 子命令，不下载），供三方预检使用。
INSTALLED_EXE="$DIR/mhminer"
INSTALLED_VER="$(installed_version "$INSTALLED_EXE")"

CHOSEN=""
CHOSEN_VER=""
CHOSEN_SOURCE=""
VERIFY="未校验哈希（本地文件）"

if [ -n "$BIN" ]; then
  # 显式 --bin 优先，旧用法完全兼容；跳过双源探测。
  [ -f "$BIN" ] || { echo "找不到指定的可执行文件: $BIN" >&2; exit 1; }
  CHOSEN="$BIN"
  CHOSEN_VER="$(version_from_name "$BIN")"
  CHOSEN_SOURCE="explicit(--bin)"
else
  # 1) 本地源：仅脚本所在目录。
  local_info=""
  if [ "$SOURCE_MODE" != "remote" ] && local_info="$(find_local_bin)"; then
    CHOSEN="${local_info%%|*}"
    CHOSEN_VER="${local_info#*|}"
    CHOSEN_SOURCE="local($SCRIPT_DIR)"
    # 同目录若有 manifest 且资产名对得上，顺手校验本地文件（不一致则拒绝安装）。
    if [ -f "$SCRIPT_DIR/manifest.json" ]; then
      local_meta="$(parse_asset "$SCRIPT_DIR/manifest.json" "$PLATFORM" || true)"
      if [ -n "$local_meta" ] && [ "$(basename "$CHOSEN")" = "${local_meta%%|*}" ]; then
        local_sha="${local_meta##*|}"
        local_got="$(sha256_of "$CHOSEN" || true)"
        if [ "$local_got" = "$local_sha" ]; then
          VERIFY="sha256 已校验（本地清单）"
        else
          echo "错误: 本地二进制 sha256 与同目录 manifest 不符（期望 $local_sha，实得 $local_got）" >&2
          exit 1
        fi
      fi
    fi
  fi

  # 2) 远程源：manifest 可达时比较版本。
  remote_name="" remote_ver="" remote_sha=""
  if [ "$SOURCE_MODE" != "local" ]; then
    if fetch_manifest "$TMP_MANIFEST" && remote_meta="$(parse_asset "$TMP_MANIFEST" "$PLATFORM")"; then
      remote_name="${remote_meta%%|*}"
      remote_rest="${remote_meta#*|}"
      remote_ver="${remote_rest%%|*}"
      remote_sha="${remote_rest#*|}"
    else
      echo "提示: 远程清单不可用（$BASE/manifest.json），改用本地安装源" >&2
    fi
  fi

  # 三方预检——候选版本（远程/脚本目录取最高）不高于已安装版本时直接退出，
  # 此时尚未下载任何二进制，避免“下载完才发现版本相同”。
  candidate_ver="$CHOSEN_VER"
  if [ -n "$remote_name" ] && { [ -z "$CHOSEN" ] || version_gt "$remote_ver" "$CHOSEN_VER"; }; then
    candidate_ver="$remote_ver"
  fi
  echo "已安装版本:   $INSTALLED_VER  ($INSTALLED_EXE)"
  echo "脚本目录版本: ${CHOSEN_VER:-无}  ($SCRIPT_DIR)"
  echo "远程版本:     ${remote_ver:-不可用}  ($BASE/manifest.json)"
  if [ -n "$candidate_ver" ] && ! version_gt "$candidate_ver" "$INSTALLED_VER"; then
    echo "当前版本不低于候选版本（$INSTALLED_VER >= $candidate_ver），跳过二进制替换（未下载二进制）"
    # 卸载只删 unit、保留二进制；版本相同也要把开机自启补回来。
    ensure_unit
    exit 0
  fi

  if [ -n "$remote_name" ] && { [ -z "$CHOSEN" ] || version_gt "$remote_ver" "$CHOSEN_VER"; }; then
    # 远程更新（或无本地源）：下载并校验；失败时除 remote 严格模式外回落本地。
    remote_ok=1
    if ! download_asset "$remote_name" "$TMP_ASSET"; then
      echo "警告: 远程资产下载失败（$BASE/$remote_name），不安装远程包" >&2
      remote_ok=0
    elif ! remote_got="$(sha256_of "$TMP_ASSET")"; then
      echo "警告: 本机无 sha256 工具，无法校验远程包，不安装远程包" >&2
      remote_ok=0
    elif [ "$remote_got" != "$remote_sha" ]; then
      echo "警告: 远程资产 sha256 不符（期望 $remote_sha，实得 $remote_got），不安装远程包" >&2
      remote_ok=0
    fi
    if [ "$remote_ok" = "1" ]; then
      CHOSEN="$TMP_ASSET"
      CHOSEN_VER="$remote_ver"
      CHOSEN_SOURCE="remote($BASE)"
      VERIFY="sha256 已校验（远程清单）"
    elif [ "$SOURCE_MODE" = "remote" ] || [ -z "$CHOSEN" ]; then
      echo "错误: --source remote 要求远程源，且远程源不可用" >&2
      exit 1
    fi
  fi

  if [ -z "$CHOSEN" ]; then
    echo "错误: 无可用安装源。请把 mhminer-$PLATFORM-v* 放到 $SCRIPT_DIR，或指定 --bin / 修复远程源" >&2
    exit 1
  fi
fi

echo "程序目录: $DIR"
echo "安装源:  $CHOSEN_SOURCE"
echo "版本:    $CHOSEN_VER"
echo "文件:    $CHOSEN"
echo "校验:    $VERIFY"
# 三方预检已在下载前完成；此处保留兜底，正常路径不会触发。
if ! version_gt "$CHOSEN_VER" "$INSTALLED_VER"; then
  echo "当前版本不低于候选版本（$INSTALLED_VER >= $CHOSEN_VER），跳过二进制替换（未下载二进制）"
  ensure_unit
  exit 0
fi
echo "决策:      候选版本更高，可继续"

if [ "$DRY_RUN" = "1" ]; then
  echo "dry-run: 仅解析安装源，未安装、未写 unit、未操作 systemd、未改防火墙"
  echo "dry-run: 防火墙计划: $([ "$OPEN_ALL_TCP" = "1" ] && echo '放行全部 TCP 入站端口' || echo '不修改防火墙')"
  exit 0
fi

# 安装目录与系统 unit 父目录可幂等创建；unit 目录是系统级路径，root 权限已在上游校验。
# 注意 DATA 是数据库文件路径而非目录，不能预创建；由程序首启自行生成。
mkdir -p "$DIR" "$UNIT_DIR"
# 复制并统一为所有者可写执行、组/其它可读执行；覆盖旧二进制前没有额外备份。
install -m 0755 "$CHOSEN" "$DIR/mhminer"
echo "已安装: $DIR/mhminer"

# 单实例检查由程序自行处理。
# unit 生成/重载/启用统一走 ensure_unit，版本跳过分支也复用它。
ensure_unit
# 系统级 unit 开机自启，不依赖登录会话，无需 linger。

# 以下全部是操作提示，不会自动查询状态、跟踪日志或读取账号；实际端口以程序配置为准。
echo
STATUS_CMD="systemctl status $UNIT"
LOG_CMD="journalctl -u $UNIT -f"
UNINSTALL_CMD="sudo $0 --uninstall"
echo "完成。状态:  $STATUS_CMD"
echo "日志:        $LOG_CMD"
echo "后台地址:    http://127.0.0.1:<web_port>/ （默认 8888，以设置页为准）"
# 账号查询需要用户另行执行，因此安装过程不会把敏感信息写到日志或 unit。
echo "账号口令:    $DIR/mhminer -show-credentials"
# 仅 client 分支追加矿场端说明；条件表达式返回非零不会使 set -e 退出，因为它位于命令替换中。
echo "形态:        $MODE$([ "$MODE" = client ] && echo '（矿场端）')"
echo "卸载:        $UNINSTALL_CMD"
