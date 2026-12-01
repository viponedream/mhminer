#!/usr/bin/env bash
# mhminer macOS 安装脚本（Go dist/install-macos.sh 核心契约对齐，2026-11-23）
#
#   - LaunchAgent 用户态注册（~/Library/LaunchAgents）：RunAtLoad 登录自启 +
#     KeepAlive 崩溃自拉起；**不用 sudo**（root 的 ~ 指 /var/root，与 ~/mhminer 立法冲突）
#   - 服务端 label minerhome.mhminer，矿场端 minerhome.mhminer-farm（-c 客户端模式）
#   - 安装目录 $HOME/mhminer，二进制 install -m 755
#   - Mach-O 魔数校验 cffaedfe/cafebabe（与 Go install-macos.sh 同口径：
#     比 updater.go 的 verifyMagic 多收 fat binary，此处对拍安装脚本而非自更新链）
#
# 本版形态：从本地构建产物安装（与 install-linux.sh / install-windows.ps1 一致），
# 在线下载 + manifest 拉取属 manifest 自产（DEV-138 裁决后）的前置，暂不在此实现。
#
# 用法:
#   bash install-macos.sh [server|farm] [二进制路径]
#   bash install-macos.sh uninstall
#
# 执行前提：macOS、非 root 登录用户、可用的 launchctl/plutil，以及本机架构对应的已构建二进制。
#   默认从仓库 dist/ 发现产物；不在线下载，不安装 Rust 工具链，也不请求管理员权限。
# 输入参数：第一个参数为 server、farm 或 uninstall；server/farm 可用第二个参数显式指定本地二进制。
#   farm 等价于 Windows/Linux 的 client，但本脚本的参数名保持 farm；非法模式退出 1。
# 输出：~/mhminer/mhminer、~/Library/LaunchAgents 下的 plist、~/mhminer/logs 下两个 launchd 日志。
# 权限与副作用：只写当前用户目录；安装会停止两种 LaunchAgent、覆盖二进制并加载选中形态。
#   RunAtLoad + KeepAlive 会登录自启并在进程退出后反复拉起，卸载前不会自动停止数据写入。
# 平台差异：使用 macOS 用户 GUI launchd 域；同时兼容新 bootstrap/bootout 与旧 load/unload 命令。
# 失败与回滚：set -e 会在失败处停止，但已经覆盖的二进制、已经写入的 plist 不会自动恢复。
# 幂等性：重复安装覆盖同名文件并重新加载；重复卸载可安全删除不存在的文件。
# 安全边界：只读取四字节 Mach-O 魔数，不校验完整格式、哈希、开发者签名、公证或下载来源。
# 卸载差异：uninstall 会 rm -rf 整个安装目录，包含数据库与日志；与 Linux/Windows 保留数据的策略不同。
set -euo pipefail

# 两种形态使用不同 label/plist，避免同一用户域内互相覆盖；安装与数据目录则共用。
LABEL_SERVER="minerhome.mhminer"
LABEL_FARM="minerhome.mhminer-farm"
# LaunchAgents 是当前用户登录时加载的目录，不是系统级 /Library/LaunchDaemons。
AGENT_DIR="$HOME/Library/LaunchAgents"
AGENT_SERVER="$AGENT_DIR/$LABEL_SERVER.plist"
AGENT_FARM="$AGENT_DIR/$LABEL_FARM.plist"
INSTALL_DIR="$HOME/mhminer"

# 诊断统一写 stderr，状态码只有 die 显式非零；ok/info 不参与成功判定。
die()  { echo "[!] $*" >&2; exit 1; }
info() { echo "[i] $*" >&2; }
ok()   { echo "[ok] $*" >&2; }

# macOS 自带 bash 3.2：不用关联数组 / mapfile；local 与参数展开均保持该版本可用语法。
MODE="${1:-server}"
SRC="${2:-}"

# root 的主目录是 /var/root，会导致安装位置和用户 LaunchAgent 域都偏离预期，因此直接拒绝。
if [ "$(id -u)" = "0" ]; then
  die "不要用 sudo/root 运行（root 的 ~ 是 /var/root，与 \$HOME/mhminer 冲突）"
fi

# 优先在现代 GUI 域 bootout；失败后尝试旧 unload -w。
# 两层错误都被抑制并以 true 收尾，所以“服务本来不存在”和“停止失败”都不会阻断安装/卸载。
agent_unload() {
  local plist="$1" label="$2"
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null \
    || launchctl unload -w "$plist" 2>/dev/null || true
}

# bootstrap 面向当前用户 GUI 域；旧系统回退到 load -w，两者都失败才由 die 返回非零。
# -w 会使旧式 load/unload 持久化启用状态，而不仅是本次登录会话的临时加载。
agent_load() {
  local plist="$1" label="$2"
  launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null \
    || launchctl load -w "$plist" 2>/dev/null \
    || die "launchctl 加载失败: $label"
}

do_uninstall() {
  info "卸载 mhminer (服务端 + 矿场端 LaunchAgent)..."
  # 先尝试停止两种形态，避免删除 plist 后仍有进程继续写共享数据目录。
  # agent_unload 会吞掉停止错误，因此下一步不保证旧进程已经真正退出。
  agent_unload "$AGENT_SERVER" "$LABEL_SERVER"
  agent_unload "$AGENT_FARM" "$LABEL_FARM"
  # 删除两个用户 plist；不存在时 rm -f 仍成功，保留重复卸载的幂等性。
  rm -f "$AGENT_SERVER" "$AGENT_FARM"
  ok "LaunchAgent 已移除"
  # 与其它平台不同，这里不保留数据库、配置或日志，也不要求二次确认。
  # 删除前没有备份；若安装目录是符号链接，rm -rf 处理的是链接本身而非链接目标。
  if [ -d "$INSTALL_DIR" ]; then
    rm -rf "$INSTALL_DIR"
    ok "已删除 $INSTALL_DIR（含数据与日志，卸载即销毁 — Go 六十六立法）"
  fi
}

# 生成用户 LaunchAgent 的 XML 配置；EOF 未加引号，路径和 args 会在写入时展开。
# 模板不转义 XML 特殊字符，因此含 &、< 等字符的路径可能生成无法正确解析的 plist。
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
  local mode="$1"
  # 未显式给源文件时，从脚本所在仓库的 dist/ 发现本机架构产物。
  if [ -z "$SRC" ]; then
    local root want
    root="$(cd "$(dirname "$0")/.." && pwd)"
    # 只区分 Intel amd64 与 Apple Silicon arm64；其它 uname 结果默认按 amd64 处理。
    want="darwin-amd64"
    [ "$(uname -m)" = "arm64" ] && want="darwin-arm64"
    # 优先带版本戳的 glob，取首个普通文件；不按版本排序或验证它与当前源码一致。
    for c in "$root"/dist/mhminer-"$want"-v* "$root"/dist/mhminer-"$want"; do
      [ -f "$c" ] && SRC="$c" && break
    done
  fi
  # 自动发现与显式路径都只检查普通文件存在，不检查读取权限或 Mach-O 内容。
  [ -f "$SRC" ] || die "找不到二进制: $SRC（先 ./scripts/build-all.sh host，或用第 2 参数指定）"

  # Mach-O 魔数：cffaedfe（64 位小端）/ cafebabe（通用二进制），与 Go 安装脚本同款。
  # od 把前四字节转成无空格十六进制；不足四字节或读取失败会进入 default 并拒绝安装。
  local magic
  magic=$(head -c 4 "$SRC" | od -An -tx1 | tr -d ' \n')
  case "$magic" in
    cffaedfe|cafebabe) ;;
    *) die "二进制非 macOS Mach-O (magic: $magic) — darwin 目标请用 cargo build --target x86_64-apple-darwin / aarch64-apple-darwin" ;;
  esac
  ok "Mach-O 魔数校验通过 ($magic)"

  # farm 选择独立 label/plist，并准备 -c 启动参数片段；server 不追加形态参数。
  # args 使用双引号，因此其中的 \n 是字面反斜杠加 n，不会由 Bash 自动转换成真实换行。
  local label plist args=""
  if [ "$mode" = "farm" ]; then
    label="$LABEL_FARM"; plist="$AGENT_FARM"; args="\n        <string>-c</string>"
  else
    label="$LABEL_SERVER"; plist="$AGENT_SERVER"
  fi

  # 两种形态都先 bootout，确保共享安装目录不会被旧进程占用；未选中的旧 plist 文件仍保留但不加载。
  info "停止旧实例..."
  agent_unload "$AGENT_SERVER" "$LABEL_SERVER"
  agent_unload "$AGENT_FARM" "$LABEL_FARM"

  # 部署前创建日志目录和 LaunchAgents 父目录；二者已存在时 mkdir -p 不会失败。
  info "部署二进制 → $INSTALL_DIR/mhminer ..."
  mkdir -p "$INSTALL_DIR/logs" "$AGENT_DIR"
  # install 覆盖旧文件并设置 0755；旧进程停止失败时仍可能覆盖失败，脚本不做额外等待或备份。
  install -m 755 "$SRC" "$INSTALL_DIR/mhminer"
  ok "二进制就位"

  # 先写 plist 并做语法校验，成功后才加载；任一步失败都会留下已部署的新二进制和可能的 plist。
  info "写入 LaunchAgent ($label)..."
  write_plist "$plist" "$label" "$INSTALL_DIR/mhminer" "$INSTALL_DIR" "$args"
  # bootstrap/load 成功只表示 launchd 接受任务，不等待应用端口就绪，也不验证后台可访问。
  agent_load "$plist" "$label"
  ok "LaunchAgent 已加载"

  # 仅打印人工排查命令，不自动读取状态或日志，也不输出任何账号信息。
  echo
  echo "完成。状态:  launchctl print gui/$(id -u)/$label"
  echo "日志:        $INSTALL_DIR/logs/launchd.err.log"
}

# 参数分派不接收额外选项；uninstall 忽略第二个参数，server/farm 才把它解释为二进制路径。
case "$MODE" in
  uninstall) do_uninstall ;;
  server|farm) do_install "$MODE" ;;
  *) die "用法: bash install-macos.sh [server|farm] [二进制路径] | uninstall" ;;
esac
