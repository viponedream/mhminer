#!/usr/bin/env bash
# mhminer 安装/卸载（Linux，仅 system 权限开机自启，DEV-375）。
#
# 只支持 root + 系统级 systemd unit：/etc/systemd/system + /root/mhminer + multi-user.target。
# 显式 --scope user 或非 root 运行会提示后退出；auto 一律解析为 system。
# 程序本身不要求 root，但安装形态必须是开机自启，不提供登录自启的用户级形态。
#
# 安装源（DEV-365）：--source auto|local|remote，默认 auto。
#   local  = 只从**脚本所在目录**取 mhminer-linux-<arch>-v*（用户可先下载二进制再执行安装）；
#   remote = 只从 manifest 发布源下载（默认 raw.githubusercontent.com/viponedream/mhminer/main/dist）；
#   auto   = 两边都探测：远程不可达 / 版本相同 / 本地更新 → 用本地；远程更新 → 下载远程。
#   --bin 显式路径优先于三者（兼容旧用法）；--base / MHMINER_INSTALL_BASE 覆盖远程基址。
#   --dry-run 只解析来源、校验哈希并打印，不安装、不写 unit、不操作 systemd。
# DEV-371：不带参数且 stdin 是终端时进入交互向导；--interactive 强制，--yes 全程用默认值。
#
#   sudo ./scripts/install-linux.sh [--scope auto|system] [--source auto|local|remote] [--base <url>] [--bin <file>] [--dir <dir>] [--mode server|client] [--dry-run]
#   sudo ./scripts/install-linux.sh --scope system --source local
#   sudo ./scripts/install-linux.sh                    # 无参数 → 交互向导
#   sudo ./scripts/install-linux.sh --interactive      # 强制向导（即使带了其它参数）
#   sudo ./scripts/install-linux.sh --yes              # 全部默认值，无提示
#   sudo ./scripts/install-linux.sh --uninstall
#
# --mode client = 矿场端（等价于加 -c）：只允许 `_mhs_` 隧道接入币种。矿场端必须显式指定，
# 否则库里已有的 `_mhs_` 端口会被形态纯净性门拒绝，表现为开机静默起不来。
#
# 执行前提：Linux + systemd + root/sudo（仅 system 权限开机自启）；远程源可选 curl 或 wget。
# 输入参数：--scope auto|system（user 会被拒绝）、--bin <文件>、--dir <安装目录>、--mode server|client、--source、--base、--dry-run、--uninstall、--interactive|-i、--yes|-y、-h|--help。
#   --dir 同时把数据库文件路径设为 <目录>/mhdata（由程序首启自行建库）；本脚本没有独立的数据目录参数。
# 输出：安装目录中的 mhminer、系统级 unit 文件、状态/日志/后台提示；来源与校验结果会打印。
# 权限与副作用：只写 /etc/systemd/system 并以 root 开机自启，不配置防火墙、无需 linger；非 root 或非 system 权限直接提示退出。
# 平台差异：仅适用于 systemd 的 Linux；unit 的 ExecStart 未给路径加引号，含空格的路径不受支持。
#   架构按 uname -m 选 linux-amd64 / linux-arm64，其它架构按 amd64 处理并给出提示。
# 失败与回滚：set -e 会在安装中失败处停止，但已复制的二进制、已写 unit 或已启用的服务不会自动恢复。
# 幂等性：重装会覆盖二进制和 unit；重复卸载会跳过不存在的服务，但保留数据与已安装二进制。
# 卸载残留：--uninstall 只移除 unit 与开机启用，不删除 $DIR/mhminer 与数据目录。
# 安全边界：远程包按 manifest 的 sha256 校验（不匹配绝不安装）；本地文件若无同目录清单则提示"未校验哈希"。
#   本脚本不校验签名或 Authenticode；凭据查询命令仅打印给用户。
set -euo pipefail

# DEV-371：记录是否显式给过参数；无参数且连接终端才进入向导，脚本化调用不受影响。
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
# DEV-365：双源与发布基址。默认基址与 crates/mh-admin/src/version.rs::DEFAULT_RELEASE_BASE 同源。
SOURCE_MODE="auto"
BASE="${MHMINER_INSTALL_BASE:-https://raw.githubusercontent.com/viponedream/mhminer/main/dist}"
BASE="${BASE%/}"
DRY_RUN=0
# 本地源基准取脚本所在目录：sudo 从任意 CWD 调用也能找到用户放在脚本旁的二进制。
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLATFORM="linux-amd64"
case "$(uname -m)" in
  aarch64|arm64) PLATFORM="linux-arm64" ;;
  x86_64|amd64) ;;
  *) echo "未知架构 $(uname -m)，按 linux-amd64 处理" >&2 ;;
esac

usage() {
  sed -n '2,34p' "$0"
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
    --dry-run) DRY_RUN=1; shift ;;
    --interactive|-i) INTERACTIVE=1; shift ;;
    --yes|-y) YES=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done


# ---- DEV-371：交互向导（只在终端中触发；所有函数对 bash 3.2 也安全） ----
prompt() {
  local label="$1" def="${2:-}" ans=""
  if [ -n "$def" ]; then
    printf '%s [%s]: ' "$label" "$def" >&2
  else
    printf '%s: ' "$label" >&2
  fi
  IFS= read -r ans || true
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

# DEV-413：对齐 Windows —— 卸载时从已装 systemd unit 反推安装目录。
# 只读 unit 的 ExecStart（形如 ExecStart=/path/mhminer [-c]），取其 exe 父目录；
# 没装过则返回空串，向导保留默认目录。不修改任何文件。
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
    # DEV-377：源策略固定 auto（先远程、版本不更高或不可达时用脚本目录的本地包），向导不再询问。
    SOURCE_MODE="auto"

    def_dir="/root/mhminer"
    ans="$(prompt "安装目录" "$def_dir")"
    if [ -n "$ans" ]; then DIR="$ans"; DATA="$ans/mhdata"; DIR_SET=1; fi
    # DEV-413：对齐 Windows —— 运行形态只在 install 时问；更新保留现有形态，不重复询问。
    if [ "$act" = "install" ]; then
      MODE="$(choose "运行形态" "server" "服务端:server" "矿场端:client")"
    fi
  fi

  # DEV-413：对齐 Windows —— 卸载时从已装 systemd unit 的 ExecStart 反推安装目录。
  if [ "$act" = "uninstall" ]; then
    local detected
    detected="$(installed_exe_dir 2>/dev/null || true)"
    if [ -n "$detected" ]; then DIR="$detected"; DATA="$detected/mhdata"; DIR_SET=1; fi
  fi

  echo "配置: 操作=$act 权限=system 源=$SOURCE_MODE 目录=$DIR 形态=$MODE" >&2
  if ! confirm "按以上配置继续" "y"; then
    echo "已取消" >&2
    exit 0
  fi
}

if [ "$INTERACTIVE" = "1" ] || { [ "$HAD_ARGS" -eq 0 ] && [ -t 0 ] && [ "$YES" -eq 0 ]; }; then
  run_wizard
elif [ "$HAD_ARGS" -eq 0 ] && [ ! -t 0 ]; then
  echo "提示: 非交互环境且未给参数，使用默认配置（--interactive 可强制向导）" >&2
fi

# 只允许三种源策略；拼错时早失败，不静默退化到别的策略。
case "$SOURCE_MODE" in
  auto|local|remote) ;;
  *) echo "--source 只能是 auto、local 或 remote（收到: $SOURCE_MODE）" >&2; exit 2 ;;
esac

# DEV-375：仅 system 权限开机自启。user 显式拒绝；auto 固定 system；非 root 拒绝。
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
echo "安装权限: $EFFECTIVE_SCOPE"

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

# DEV-394：版本不更高而跳过二进制替换时也要确认开机自启；install/update 正常路径复用同一函数。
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
# 单文件启动形态：不带子命令，与 Go 版一致（service 起来即服务全部端口+管理面）
# 矿场端追加 -c：形态由启动参数定义，不落库（去掉参数重启即回全功能）
ExecStart=$DIR/mhminer$MODE_ARGS
Restart=on-failure
RestartSec=5
# 万级连接 fd 上限（Go mhminer.service:13 同款）：不放开会先撞 fd 限制再谈连接数上限
LimitNOFILE=65536
# 优雅退出：程序在 SIGINT/SIGTERM 上关监听；这里给足排空时间（Go 为 30s）。
# TimeoutStopSec 到期后 systemd 可强制结束进程，因此它不是无限等待，也不保证所有连接都已排空。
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
}

if [ "$UNINSTALL" = "1" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "dry-run: 将停止服务、取消开机自启并移除 $UNIT_DIR/$UNIT（保留 $DIR 与 $DATA）"
    exit 0
  fi
  # 仅 system 权限：停止并取消开机启用；总线不可用时错误被吞掉，后续仍按 exe 路径兜底。
  systemctl_ctl disable --now "$UNIT" 2>/dev/null || true
  # DEV-393：等 systemd 真正停完，最多 10s；仍 active 就报错退出，不留"卸载了还在跑"。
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
  echo "后台已停止、开机自启已取消，已移除 $UNIT（数据目录 $DATA 保留：卸载程序不等于销毁配置与凭据）"
  if [ "$state" = "active" ]; then
    echo "警告: $UNIT 仍报告 active，请手工检查" >&2
    exit 1
  fi
  exit 0
fi

# ---- DEV-365：版本比较与双源解析（各安装脚本自包含，便于单文件分发） ----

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
# DEV-367：读取已安装/运行中二进制的版本；不可执行或无版本输出时按最低版本处理。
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

# DEV-378：已安装版本提前读取（本地 exe 的 version 子命令，不下载），供三方预检使用。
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

  # DEV-378：三方预检——候选版本（远程/脚本目录取最高）不高于已安装版本时直接退出，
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
    # DEV-394：卸载只删 unit、保留二进制；版本相同也要把开机自启补回来。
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
# DEV-378：三方预检已在下载前完成；此处保留兜底，正常路径不会触发。
if ! version_gt "$CHOSEN_VER" "$INSTALLED_VER"; then
  echo "当前版本不低于候选版本（$INSTALLED_VER >= $CHOSEN_VER），跳过二进制替换（未下载二进制）"
  ensure_unit
  exit 0
fi
echo "决策:      候选版本更高，可继续"

if [ "$DRY_RUN" = "1" ]; then
  echo "dry-run: 仅解析安装源，未安装、未写 unit、未操作 systemd"
  exit 0
fi

# 安装目录与系统 unit 父目录可幂等创建；unit 目录是系统级路径，root 权限已在上游校验。
# 注意 DATA 是**数据库文件路径**（程序默认在 exe 同目录用 mhdata，并在其旁生成 .key/.lock），不是目录：
# 不能 mkdir -p 它，否则 sqlite 把目录当库文件打开会报 "unable to open database file"。
# 程序首启会自行创建库文件；若目录已存在（历史脚本遗留）也不动它，交由用户处理。
mkdir -p "$DIR" "$UNIT_DIR"
# 复制并统一为所有者可写执行、组/其它可读执行；覆盖旧二进制前没有额外备份。
install -m 0755 "$CHOSEN" "$DIR/mhminer"
echo "已安装: $DIR/mhminer"

# 单实例锁由程序自己拿（<库>.lock），脚本不做任何抢占。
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
echo "形态:        $MODE$([ "$MODE" = client ] && echo '（矿场端：管理面仅 _mhs_ 币种，抽水入口已锁）')"
echo "卸载:        $UNINSTALL_CMD"
