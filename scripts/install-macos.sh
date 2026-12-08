#!/usr/bin/env bash
# mhminer macOS 安装脚本（仅 LaunchDaemon 系统级开机自启，DEV-375）
#
#   - 只支持 root + LaunchDaemon + /Library/mhminer；--scope user 或非 root 运行提示后退出
#   - auto 一律解析为 system；RunAtLoad + KeepAlive 开机自启并在进程退出后拉起
#   - 服务端 label minerhome.mhminer，矿场端 minerhome.mhminer-farm（-c 客户端模式）
#   - 二进制 install -m 755，数据同目录 /Library/mhminer/mhdata
#   - Mach-O 魔数校验 cffaedfe/cafebabe（与 Go install-macos.sh 同口径：
#     比 updater.go 的 verifyMagic 多收 fat binary，此处对拍安装脚本而非自更新链）
#
# 安装源（DEV-365）：--source auto|local|remote，默认 auto，三平台语义一致。
#   local  = 只从脚本所在目录取 mhminer-darwin-{universal2,<arch>}-v*；
#   remote = 只从 manifest 发布源下载，darwin-amd64/arm64 找不到时回退 darwin-universal2；
#   auto   = 远程不可达 / 版本相同 / 本地更新 → 用本地；远程更新 → 下载远程。
#   旧的 "第 2 位置参数 = 二进制路径" 与新的 --bin 等价；--base / MHMINER_INSTALL_BASE 覆盖基址。
#   --dry-run 只解析来源、校验哈希与 Mach-O，不安装、不改 LaunchDaemon。
# DEV-371：不带参数且 stdin 是终端时进入交互向导；--interactive 强制，--yes 全程用默认值。
#
# 用法:
#   sudo bash install-macos.sh [server|farm] [二进制路径] [--scope auto|system] [--dir <dir>] [--source auto|local|remote] [--base <url>] [--dry-run]
#   bash install-macos.sh                         # 无参数 → 交互向导
#   bash install-macos.sh --interactive           # 强制向导
#   bash install-macos.sh --yes                   # 全部默认值，无提示
#   bash install-macos.sh uninstall
#
# 执行前提：macOS 与可用的 launchctl/plutil + root/sudo（仅 system 权限开机自启）；远程源可选 curl 或 wget。
#   默认 auto 会尝试远程；离线时自动回落到脚本目录内的本地二进制。
# 输入参数：位置参数 server / farm / uninstall（farm = Windows/Linux 的 client）；
#   可选 --scope auto|system（user 会被拒绝）、--dir <目录>、--bin <文件>、--source、--base、--dry-run、--interactive|-i、--yes|-y、-h|--help。
# 输出：默认 /Library/mhminer（可用 --dir 覆盖）与 /Library/LaunchDaemons 下的 plist 与 logs。
# 权限与副作用：只写 /Library 并需 root，覆盖二进制并加载 LaunchDaemon；非 root 或非 system 权限直接提示退出。
#   RunAtLoad + KeepAlive 会开机自启并在进程退出后反复拉起，卸载前不会自动停止数据写入。
# 平台差异：固定用 system 域 launchd；兼容 bootstrap/bootout 与旧 load/unload。
# 失败与回滚：set -e 会在失败处停止，但已经覆盖的二进制、已经写入的 plist 不会自动恢复。
# 幂等性：重复安装覆盖同名文件并重新加载；重复卸载可安全删除不存在的文件。
# 安全边界：远程包按 manifest 的 sha256 校验（不匹配绝不安装）并查 Mach-O 魔数；
#   本地文件若无同目录清单则提示未校验哈希。不校验开发者签名或公证。
# DEV-413：卸载策略与 Linux/Windows 统一 —— 只删 LaunchDaemon plist，保留安装目录、
#   二进制、数据库与日志（卸载程序不等于销毁配置与凭据）。
set -euo pipefail

# DEV-371：无参数且连接终端才进入向导；脚本化调用保持静默默认值。
HAD_ARGS=$#
INTERACTIVE=0
YES=0

# 两种形态使用不同 label/plist，避免同一域内互相覆盖；安装与数据目录则共用。
SCOPE="system"
EFFECTIVE_SCOPE="system"
LABEL_SERVER="minerhome.mhminer"
LABEL_FARM="minerhome.mhminer-farm"
# 仅 system 权限：LaunchDaemons 开机加载，安装目录固定 /Library/mhminer。
AGENT_DIR="/Library/LaunchDaemons"
AGENT_SERVER="$AGENT_DIR/$LABEL_SERVER.plist"
AGENT_FARM="$AGENT_DIR/$LABEL_FARM.plist"
INSTALL_DIR="/Library/mhminer"
AGENT_DOMAIN="system"

# DEV-365：双源默认值。基址与 Linux/Windows 安装脚本及 version.rs 同源。
SOURCE_MODE="auto"
BASE="${MHMINER_INSTALL_BASE:-https://raw.githubusercontent.com/viponedream/mhminer/main/dist}"
BASE="${BASE%/}"
DRY_RUN=0
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ARCH="amd64"
[ "$(uname -m)" = "arm64" ] && ARCH="arm64"
PLATFORM="darwin-$ARCH"

# 诊断统一写 stderr，状态码只有 die 显式非零；ok/info 不参与成功判定。
die()  { echo "[!] $*" >&2; exit 1; }
info() { echo "[i] $*" >&2; }
ok()   { echo "[ok] $*" >&2; }

# macOS 自带 bash 3.2：不用关联数组 / mapfile；local 与参数展开均保持该版本可用语法。
# DEV-371：只有 server/farm/uninstall 才当位置参数，开关不能被首参吞噬。
MODE="server"
if [ $# -gt 0 ]; then
  case "$1" in
    server|farm|uninstall) MODE="$1"; shift ;;
  esac
fi
SRC=""
while [ $# -gt 0 ]; do
  case "$1" in
    server|farm|uninstall) MODE="$1"; shift ;;
    --scope) SCOPE="$2"; shift 2 ;;
    --dir) INSTALL_DIR="$2"; shift 2 ;;
    --bin) SRC="$2"; shift 2 ;;
    --source) SOURCE_MODE="$2"; shift 2 ;;
    --base) BASE="${2%/}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --interactive|-i) INTERACTIVE=1; shift ;;
    --yes|-y) YES=1; shift ;;
    -h|--help) sed -n '2,34p' "$0"; exit 0 ;;
    *) if [ -z "$SRC" ]; then SRC="$1"; shift; else die "未知参数: $1"; fi ;;
  esac
done


# ---- DEV-371：交互向导（bash 3.2 安全） ----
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

# DEV-413：对齐 Windows —— 卸载时从已装 LaunchDaemon 反推安装目录。
# 优先取 ProgramArguments[0]（exe 路径）的父目录；取不到则用 WorkingDirectory。
# 只读已装服务定义，不改任何文件；没装过则返回空串，向导保留默认目录。
installed_exe_dir() {
  local plist="" exe="" workdir=""
  for plist in "$AGENT_SERVER" "$AGENT_FARM"; do
    [ -f "$plist" ] || continue
    if command -v plutil >/dev/null 2>&1; then
      exe="$(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null || true)"
      workdir="$(plutil -extract WorkingDirectory raw -o - "$plist" 2>/dev/null || true)"
    fi
    if [ -z "$exe" ]; then
      exe="$(sed -n 's/.*<string>\(.*\/mhminer\)<\/string>.*/\1/p' "$plist" 2>/dev/null | head -1)"
    fi
    if [ -n "$exe" ] && [ -d "$(dirname "$exe")" ]; then
      dirname "$exe"
      return 0
    fi
    if [ -n "$workdir" ] && [ -d "$workdir" ]; then
      printf '%s\n' "$workdir"
      return 0
    fi
  done
  return 0
}

run_wizard() {
  local act ans
  echo "== mhminer macOS 安装向导（仅 system 权限，需 root）== " >&2
  act="$(choose "操作" "install" "安装:install" "更新:update" "卸载:uninstall")"
  if [ "$act" = "uninstall" ]; then
    MODE="uninstall"
  else
    SCOPE="system"
    # DEV-377：源策略固定 auto（先远程、版本不更高或不可达时用脚本目录的本地包），向导不再询问。
    SOURCE_MODE="auto"
    ans="$(prompt "安装目录" "$INSTALL_DIR")"
    if [ -n "$ans" ]; then INSTALL_DIR="$ans"; fi
    # DEV-413：对齐 Windows —— 运行形态只在 install 时问；更新保留现有形态，不重复询问。
    # 取值仍用 macOS 内部约定的 farm（等价 Windows/Linux 的 client），仅显示文案对齐。
    if [ "$act" = "install" ]; then
      MODE="$(choose "运行形态" "server" "服务端:server" "矿场端:farm")"
    fi
  fi

  # DEV-413：对齐 Windows —— 卸载时从已装 LaunchDaemon 的 exe 路径反推安装目录。
  if [ "$act" = "uninstall" ]; then
    local detected
    detected="$(installed_exe_dir 2>/dev/null || true)"
    if [ -n "$detected" ]; then INSTALL_DIR="$detected"; fi
  fi

  echo "配置: 操作=$act 权限=system 源=$SOURCE_MODE 目录=$INSTALL_DIR 形态=$MODE" >&2
  if ! confirm "按以上配置继续" "y"; then
    echo "已取消" >&2
    exit 0
  fi
}

if [ "$INTERACTIVE" = "1" ] || { [ "$HAD_ARGS" -eq 0 ] && [ -t 0 ] && [ "$YES" -eq 0 ]; }; then
  run_wizard
elif [ "$HAD_ARGS" -eq 0 ] && [ ! -t 0 ]; then
  info "非交互环境且未给参数，使用默认配置（--interactive 可强制向导）"
fi

case "$SOURCE_MODE" in
  auto|local|remote) ;;
  *) die "--source 只能是 auto、local 或 remote（收到: $SOURCE_MODE）" ;;
esac

# DEV-375：仅 system 权限开机自启。user 显式拒绝；auto 固定 system；非 root 拒绝。
case "$SCOPE" in
  auto|system) ;;
  user) die "仅支持 system 权限开机自启；--scope user（登录自启）已停用" ;;
  *) die "--scope 只能是 auto 或 system（收到: $SCOPE）" ;;
esac
EFFECTIVE_SCOPE="system"
if [ "$(id -u)" != "0" ]; then
  die "仅支持 system 权限开机自启，请用 sudo/root 运行（--scope user 已停用）"
fi
info "安装权限: $EFFECTIVE_SCOPE"
info "安装目录: $INSTALL_DIR"

# 优先按当前权限 bootout；失败后尝试旧 unload -w。
# 两层错误都被抑制并以 true 收尾，所以“服务本来不存在”和“停止失败”都不会阻断安装/卸载。
agent_unload() {
  local plist="$1" label="$2"
  launchctl bootout system "$plist" 2>/dev/null || launchctl unload -w "$plist" 2>/dev/null || true
}

# DEV-393：卸载后不允许服务还留在 launchd 里。bootout/unload 可能失败，等最多 10s 仍未卸载就报错。
agent_wait_unloaded() {
  local label="$1" i=0
  while launchctl print "system/$label" >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -ge 40 ] && return 1
    sleep 0.25
  done
  return 0
}

# 兜底只结束安装目录这一份 exe，避免误杀手工启动的同名程序。
agent_kill_residual() {
  local exe="$INSTALL_DIR/mhminer" pid cmd
  for pid in $(pgrep -x mhminer 2>/dev/null || true); do
    cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    case "$cmd" in
      "$exe"|"$exe "*) kill "$pid" 2>/dev/null || true ;;
    esac
  done
}

# bootstrap 面向当前权限域；旧系统回退到 load -w，两者都失败才由 die 返回非零。
# -w 会使旧式 load/unload 持久化启用状态，而不仅是本次登录会话的临时加载。
agent_load() {
  local plist="$1" label="$2"
  launchctl bootstrap system "$plist" 2>/dev/null || launchctl load -w "$plist" 2>/dev/null \
    || die "launchctl 加载失败: $label"
}

# DEV-394：版本不更高而跳过二进制替换时也要确认 LaunchDaemon；install/update 正常路径复用。
ensure_launchd() {
  local mode="$1" label plist args=""
  if [ "$mode" = "farm" ]; then
    label="$LABEL_FARM"; plist="$AGENT_FARM"; args=$'\n        <string>-c</string>'
  else
    label="$LABEL_SERVER"; plist="$AGENT_SERVER"
  fi
  mkdir -p "$AGENT_DIR"
  write_plist "$plist" "$label" "$INSTALL_DIR/mhminer" "$INSTALL_DIR" "$args"
  # 先卸载再加载，避免 bootstrap 对已加载 label 报 already loaded；健康检查失败则由 agent_load 报红。
  agent_unload "$plist" "$label"
  agent_load "$plist" "$label"
  ok "开机自启: 已确认 LaunchDaemon $label 已加载"
}

do_uninstall() {
  info "卸载 mhminer (服务端 + 矿场端 LaunchDaemon)..."
  # 先尝试停止两种形态，避免删除 plist 后仍有进程继续写共享数据目录。
  agent_unload "$AGENT_SERVER" "$LABEL_SERVER"
  agent_unload "$AGENT_FARM" "$LABEL_FARM"
  # DEV-393：unload 失败或进程仍存活时，按安装目录 exe 路径兜底结束。
  agent_kill_residual
  stale=0
  agent_wait_unloaded "$LABEL_SERVER" || stale=1
  agent_wait_unloaded "$LABEL_FARM" || stale=1
  # 删除两个 plist；不存在时 rm -f 仍成功，保留重复卸载的幂等性。
  rm -f "$AGENT_SERVER" "$AGENT_FARM"
  ok "后台已停止、开机自启已取消，$AGENT_DOMAIN plist 已移除"
  # DEV-413：对齐 Windows/Linux —— 只删服务定义，保留安装目录、二进制、数据库与日志。
  # 卸载程序不等于销毁配置与凭据；需要彻底清理时由用户手工处理目录。
  if [ -d "$INSTALL_DIR" ]; then
    ok "已保留 $INSTALL_DIR（数据与配置未删除；卸载程序不等于销毁凭据）"
  fi
  if [ "$stale" -ne 0 ]; then
    echo "警告: LaunchDaemon 仍加载或进程仍在运行，请手工检查" >&2
    exit 1
  fi
}

# ---- DEV-365：版本比较与双源解析（安装脚本需可单文件分发，故各自内联一套） ----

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

version_from_name() {
  local n
  n="$(basename "$1")"
  case "$n" in
    *-v*) printf 'v%s\n' "${n#*-v}" ;;
    *) printf 'v0.0.0-0\n' ;;
  esac
}

# 同时认 universal2 与本机薄切片，取版本最高的那一个。
find_local_bin() {
  local best="" best_ver="v0.0.0-0" c ver
  for c in "$SCRIPT_DIR"/mhminer-darwin-universal2-v* "$SCRIPT_DIR"/mhminer-darwin-universal2 \
           "$SCRIPT_DIR"/mhminer-darwin-"$ARCH"-v* "$SCRIPT_DIR"/mhminer-darwin-"$ARCH"; do
    [ -f "$c" ] || continue
    ver="$(version_from_name "$c")"
    if [ -z "$best" ] || version_gt "$ver" "$best_ver"; then
      best="$c"; best_ver="$ver"
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s|%s' "$best" "$best_ver"
}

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

parse_asset() {
  local file="$1" key="$2" block name sha ver
  block="$(sed -n "/\"$key\"[[:space:]]*:/,/}/p" "$file" | head -n 8)"
  name="$(printf '%s\n' "$block" | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  sha="$(printf '%s\n' "$block" | sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  [ -n "$name" ] && [ -n "$sha" ] || return 1
  ver="$(version_from_name "$name")"
  printf '%s|%s|%s' "$name" "$ver" "$sha"
}

# 先找本机架构键，缺失再用 universal2（与自更新 select_asset 的回退顺序一致）。
parse_remote_asset() {
  local file="$1"
  parse_asset "$file" "$PLATFORM" || parse_asset "$file" darwin-universal2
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
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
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

# 生成系统级 LaunchDaemon 的 XML 配置；EOF 未加引号，路径和 args 会在写入时展开。
# DEV-386：ProgramArguments 不传 -data —— 程序默认即为 exe 同目录的 mhdata，三端统一。
write_plist() {
  local plist="$1" label="$2" exe="$3" workdir="$4" args="$5"
  # 普通重定向覆盖旧 plist；失败时可能留下半文件，且没有安装前备份。
  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>$exe</string>$args
    </array>
    <key>WorkingDirectory</key><string>$workdir</string>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Background</string>
    <key>StandardOutPath</key><string>$workdir/logs/launchd.out.log</string>
    <key>StandardErrorPath</key><string>$workdir/logs/launchd.err.log</string>
</dict>
</plist>
EOF
  # plutil -lint 只验证属性列表语法，不检查目标 exe 是否存在、是否可运行或是否经过签名公证。
  plutil -lint "$plist" >/dev/null || die "plist 校验失败: $plist"
}

do_install() {
  info "权限: $EFFECTIVE_SCOPE / 目录: $INSTALL_DIR"
  local mode="$1"
  local CHOSEN="" CHOSEN_VER="" CHOSEN_SOURCE="" VERIFY="未校验哈希（本地文件）"
  local INSTALLED_EXE="$INSTALL_DIR/mhminer"
  local INSTALLED_VER="$(installed_version "$INSTALLED_EXE")"

  if [ -n "$SRC" ]; then
    [ -f "$SRC" ] || die "找不到指定的二进制: $SRC"
    CHOSEN="$SRC"; CHOSEN_VER="$(version_from_name "$SRC")"; CHOSEN_SOURCE="explicit(--bin)"
  else
    local local_info=""
    if [ "$SOURCE_MODE" != "remote" ] && local_info="$(find_local_bin)"; then
      CHOSEN="${local_info%%|*}"; CHOSEN_VER="${local_info#*|}"
      CHOSEN_SOURCE="local($SCRIPT_DIR)"
      if [ -f "$SCRIPT_DIR/manifest.json" ]; then
        local_meta="$(parse_remote_asset "$SCRIPT_DIR/manifest.json" || true)"
        if [ -n "$local_meta" ] && [ "$(basename "$CHOSEN")" = "${local_meta%%|*}" ]; then
          local_sha="${local_meta##*|}"
          local_got="$(sha256_of "$CHOSEN" || true)"
          if [ "$local_got" = "$local_sha" ]; then
            VERIFY="sha256 已校验（本地清单）"
          else
            die "本地二进制 sha256 与同目录 manifest 不符（期望 $local_sha，实得 $local_got）"
          fi
        fi
      fi
    fi

    local remote_name="" remote_ver="" remote_sha="" remote_meta=""
    if [ "$SOURCE_MODE" != "local" ]; then
      if fetch_manifest "$TMP_MANIFEST" && remote_meta="$(parse_remote_asset "$TMP_MANIFEST")"; then
        remote_name="${remote_meta%%|*}"
        remote_rest="${remote_meta#*|}"
        remote_ver="${remote_rest%%|*}"
        remote_sha="${remote_rest#*|}"
      else
        info "远程清单不可用（$BASE/manifest.json），改用本地安装源"
      fi
    fi

    # DEV-378：三方预检——候选版本（远程/脚本目录取最高）不高于已安装版本时直接退出，
    # 此时尚未下载任何二进制，避免“下载完才发现版本相同”。
    local candidate_ver="$CHOSEN_VER"
    if [ -n "$remote_name" ] && { [ -z "$CHOSEN" ] || version_gt "$remote_ver" "$CHOSEN_VER"; }; then
      candidate_ver="$remote_ver"
    fi
    info "已安装版本:   $INSTALLED_VER  ($INSTALLED_EXE)"
    info "脚本目录版本: ${CHOSEN_VER:-无}  ($SCRIPT_DIR)"
    info "远程版本:     ${remote_ver:-不可用}  ($BASE/manifest.json)"
    if [ -n "$candidate_ver" ] && ! version_gt "$candidate_ver" "$INSTALLED_VER"; then
      echo "当前版本不低于候选版本（$INSTALLED_VER >= $candidate_ver），跳过二进制替换（未下载二进制）"
      ensure_launchd "$mode"
      exit 0
    fi

    if [ -n "$remote_name" ] && { [ -z "$CHOSEN" ] || version_gt "$remote_ver" "$CHOSEN_VER"; }; then
      local remote_ok=1 remote_got=""
      if ! download_asset "$remote_name" "$TMP_ASSET"; then
        info "远程资产下载失败（$BASE/$remote_name），不安装远程包"
        remote_ok=0
      elif ! remote_got="$(sha256_of "$TMP_ASSET")"; then
        info "本机无 sha256 工具，无法校验远程包，不安装远程包"
        remote_ok=0
      elif [ "$remote_got" != "$remote_sha" ]; then
        info "远程资产 sha256 不符（期望 $remote_sha，实得 $remote_got），不安装远程包"
        remote_ok=0
      fi
      if [ "$remote_ok" = "1" ]; then
        CHOSEN="$TMP_ASSET"; CHOSEN_VER="$remote_ver"
        CHOSEN_SOURCE="remote($BASE)"; VERIFY="sha256 已校验（远程清单）"
      elif [ "$SOURCE_MODE" = "remote" ] || [ -z "$CHOSEN" ]; then
        die "--source remote 要求远程源，且远程源不可用"
      fi
    fi

    [ -n "$CHOSEN" ] || die "无可用安装源：请把 mhminer-darwin-* 放到 $SCRIPT_DIR，或用第 2 参数指定"
  fi

  info "安装源: $CHOSEN_SOURCE"
  info "版本:   $CHOSEN_VER"
  info "校验:   $VERIFY"
  # DEV-378：三方预检已在下载前完成；此处保留兜底，正常路径不会触发。
  if ! version_gt "$CHOSEN_VER" "$INSTALLED_VER"; then
    echo "当前版本不低于候选版本（$INSTALLED_VER >= $CHOSEN_VER），跳过二进制替换（未下载二进制）"
    ensure_launchd "$mode"
    exit 0
  fi
  echo "决策:      候选版本更高，可继续"


  # Mach-O 魔数：cffaedfe（64 位小端）/ cafebabe（通用二进制），与 Go 安装脚本同款。
  # od 把前四字节转成无空格十六进制；不足四字节或读取失败会进入 default 并拒绝安装。
  local magic
  magic=$(head -c 4 "$CHOSEN" | od -An -tx1 | tr -d ' \n')
  case "$magic" in
    cffaedfe|cafebabe) ;;
    *) die "二进制非 macOS Mach-O (magic: $magic) — darwin 目标请用 cargo build --target x86_64-apple-darwin / aarch64-apple-darwin" ;;
  esac
  ok "Mach-O 魔数校验通过 ($magic)"

  if [ "$DRY_RUN" = "1" ]; then
    ok "dry-run: 仅解析安装源，未安装、未改 LaunchDaemon"
    return 0
  fi

  # farm 选择独立 label/plist，并准备 -c 启动参数片段；server 不追加形态参数。
  # DEV-402：args 用 ANSI-C 引号生成真实换行，避免字面 \n 混进 plist 的数组文本。
  local label plist args=""
  if [ "$mode" = "farm" ]; then
    label="$LABEL_FARM"; plist="$AGENT_FARM"; args=$'\n        <string>-c</string>'
  else
    label="$LABEL_SERVER"; plist="$AGENT_SERVER"
  fi

  # 两种形态都先 bootout，确保共享安装目录不会被旧进程占用；未选中的旧 plist 文件仍保留但不加载。
  info "停止旧实例..."
  agent_unload "$AGENT_SERVER" "$LABEL_SERVER"
  agent_unload "$AGENT_FARM" "$LABEL_FARM"

  # 部署前创建日志目录和 LaunchDaemons 父目录；二者已存在时 mkdir -p 不会失败。
  info "部署二进制 → $INSTALL_DIR/mhminer ..."
  mkdir -p "$INSTALL_DIR/logs" "$AGENT_DIR"
  # install 覆盖旧文件并设置 0755；旧进程停止失败时仍可能覆盖失败，脚本不做额外等待或备份。
  install -m 755 "$CHOSEN" "$INSTALL_DIR/mhminer"
  ok "二进制就位"

  # 写 plist + 加载统一走 ensure_launchd，版本跳过分支也复用它。
  ensure_launchd "$mode"

  # 仅打印人工排查命令，不自动读取状态或日志，也不输出任何账号信息。
  echo
  STATUS_CMD="launchctl print system/$label"
  echo "完成。状态:  $STATUS_CMD"
  echo "日志:        $INSTALL_DIR/logs/launchd.err.log"
}

# 位置参数与开关混合解析已在文件头部完成；uninstall 忽略二进制相关参数。
case "$MODE" in
  uninstall) do_uninstall ;;
  server|farm) do_install "$MODE" ;;
  *) die "用法: sudo bash install-macos.sh [server|farm] [二进制路径] [--scope auto|system] [--source auto|local|remote] [--base <url>] [--dry-run] | uninstall" ;;
esac
