#!/usr/bin/env bash
# mhminer 安装/卸载（Linux，用户级 systemd）。
#
# 对应 MIGRATION.md §12.3「服务化 = 脚本」：不引入进程内守护逻辑，注册一个
# user unit 即可；`loginctl enable-linger` 让服务在无登录会话时也活着。
#
#   ./scripts/install-linux.sh [--bin ./dist/mhminer-linux-amd64-v0.1.0-<戳>] [--dir ~/mhminer] [--mode server|client]
#   ./scripts/install-linux.sh --uninstall
#
# --mode client = 矿场端（等价于加 -c）：只允许 `_mhs_` 隧道接入币种。矿场端必须显式指定，
# 否则库里已有的 `_mhs_` 端口会被形态纯净性门拒绝，表现为开机静默起不来。
#
# 执行前提：Linux 用户已启用 systemd --user，具备 Cargo 构建产物或可执行文件，并能写自己的主目录。
#   注册用户服务不需要 sudo；首次使用可能需要可用的登录会话或 D-Bus 用户总线。
# 输入参数：--bin <文件>、--dir <安装目录>、--mode server|client、--uninstall、-h|--help。
#   --dir 同时把数据库默认位置设为 <目录>/mhdata；本脚本没有独立的数据目录参数。
# 输出：安装目录中的 mhminer、用户 unit 文件、状态/日志/后台提示；不生成发布清单或签名。
# 权限与副作用：安装、启停用户服务、启用 linger 并可能监听服务端口；不需要 root，也不配置防火墙。
# 平台差异：仅适用于 systemd + loginctl 的 Linux；unit 的 ExecStart 未给路径加引号，含空格的路径不在保证范围。
# 失败与回滚：set -e 会在安装中失败处停止，但已复制的二进制、已写 unit 或已启用的服务不会自动恢复。
# 幂等性：重装会覆盖二进制和 unit；重复卸载会跳过不存在的服务，但保留数据与已安装二进制。
# 卸载残留：--uninstall 不撤销 loginctl enable-linger，也不删除 $DIR/mhminer；这与“移除服务”不是同一范围。
# 安全边界：只检查源文件存在，不校验哈希、签名或可执行格式；凭据查询命令仅打印给用户，不在安装时执行。
set -euo pipefail

# 默认安装与数据都位于当前用户主目录；UNIT_DIR 是 systemd 用户单元的标准搜索目录。
BIN=""
DIR="$HOME/mhminer"
DATA="$HOME/mhminer/mhdata"
MODE="server"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT="mhminer.service"
UNINSTALL=0

# 手写参数循环只支持上方列出的开关；带值参数直接取下一项，缺失值会由 set -u 触发非零退出。
while [ $# -gt 0 ]; do
  case "$1" in
    # --bin 只记录路径，稍后再验证；使用相对路径时的解释基准是调用脚本时的工作目录。
    --bin) BIN="$2"; shift 2 ;;
    # --dir 必须同步重算 DATA，否则会出现安装目录改变但数据库仍指向默认目录的意外行为。
    --dir) DIR="$2"; DATA="$2/mhdata"; shift 2 ;;
    # 形态到下一步才校验；参数顺序不影响最终选定的模式。
    --mode) MODE="$2"; shift 2 ;;
    --uninstall) UNINSTALL=1; shift ;;
    # 帮助文本仍读取原文件头 2–10 行，新增说明放在这些行之后，避免改变 --help 的输出范围。
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

# 只允许两种启动形态；server 不附加参数，client 在 ExecStart 尾部追加 -c。
case "$MODE" in
  server) MODE_ARGS="" ;;
  client) MODE_ARGS=" -c" ;;
  *) echo "--mode 只能是 server 或 client（收到: $MODE）" >&2; exit 2 ;;
esac

if [ "$UNINSTALL" = "1" ]; then
  # 同时停止并取消开机启用；用户总线不可用时错误被吞掉，因此后续仍尝试删除 unit。
  systemctl --user disable --now "$UNIT" 2>/dev/null || true
  # 只删除服务定义，不删除安装目录、二进制或数据库；rm -f 让重复卸载保持幂等。
  rm -f "$UNIT_DIR/$UNIT"
  # 重新加载用户 systemd 配置；失败只报告被抑制，脚本仍以成功退出。
  systemctl --user daemon-reload || true
  echo "已移除 $UNIT（数据目录 $DATA 保留：卸载程序不等于销毁配置与凭据）"
  # 不清理 linger，也不回滚安装期已复制的 exe；需要彻底清理时必须另行手动处理。
  exit 0
fi

if [ -z "$BIN" ]; then
  # 编译产物统一在 dist/（scripts/build-all.sh 产出），不再退回 target/release。
  # 依次匹配带版本戳和无戳名称，取 glob 展开后的第一个普通文件；不比较版本新旧，也不校验内容。
  for c in ./dist/mhminer-linux-amd64-v* ./dist/mhminer-linux-amd64; do
    [ -f "$c" ] && BIN="$c" && break
  done
fi
# 自动发现与显式 --bin 共用同一存在性检查；目录或不可读路径不会被当作有效二进制继续安装。
[ -n "$BIN" ] && [ -f "$BIN" ] || { echo "找不到 mhminer 可执行文件，请用 --bin 指定" >&2; exit 1; }

# 安装、数据和用户 unit 父目录都可幂等创建；路径均来自用户参数或主目录，不触碰系统级目录。
mkdir -p "$DIR" "$DATA" "$UNIT_DIR"
# 复制并统一为所有者可写执行、组/其它可读执行；覆盖旧二进制前没有额外备份。
install -m 0755 "$BIN" "$DIR/mhminer"
echo "已安装: $DIR/mhminer"

# 单实例锁由程序自己拿（<库>.lock），脚本不做任何抢占。
# 使用未加引号的 EOF，使 DIR、DATA 和 MODE_ARGS 在写入时展开；这也意味着路径中的空白不会被自动保护。
# 覆盖 unit 是原子性较低的普通重定向：写入中失败可能留下不完整文件，后续 daemon-reload/enable 才会暴露问题。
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
ExecStart=$DIR/mhminer -data $DATA$MODE_ARGS
Restart=on-failure
RestartSec=5
# 万级连接 fd 上限（Go mhminer.service:13 同款）：不放开会先撞 fd 限制再谈连接数上限
LimitNOFILE=65536
# 优雅退出：程序在 SIGINT/SIGTERM 上关监听；这里给足排空时间（Go 为 30s）。
# TimeoutStopSec 到期后 systemd 可强制结束进程，因此它不是无限等待，也不保证所有连接都已排空。
KillSignal=SIGTERM
TimeoutStopSec=30

[Install]
WantedBy=default.target
EOF

# 先重载 unit 定义，再启用并立即启动；两步均失败时由 set -e 终止，但不会撤销已写文件。
systemctl --user daemon-reload
systemctl --user enable --now "$UNIT"
# 无登录会话也要活着（否则 SSH 断开后服务跟着停）。
# linger 是用户级持久设置，不是本次服务的自动回滚项；权限不足或 logind 不可用时静默跳过。
if command -v loginctl >/dev/null 2>&1; then
  loginctl enable-linger "$(id -un)" 2>/dev/null || true
fi

# 以下全部是操作提示，不会自动查询状态、跟踪日志或读取账号；实际端口以程序配置为准。
echo
echo "完成。状态:  systemctl --user status $UNIT"
echo "日志:        journalctl --user -u $UNIT -f"
echo "后台地址:    http://127.0.0.1:<web_port>/ （默认 8888，以设置页为准）"
# 账号查询需要用户另行执行，因此安装过程不会把敏感信息写到日志或 unit。
echo "账号口令:    $DIR/mhminer -show-credentials -data $DATA"
# 仅 client 分支追加矿场端说明；条件表达式返回非零不会使 set -e 退出，因为它位于命令替换中。
echo "形态:        $MODE$([ "$MODE" = client ] && echo '（矿场端：管理面仅 _mhs_ 币种，抽水入口已锁）')"
echo "卸载:        $0 --uninstall"
