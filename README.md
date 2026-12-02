# mhminer

矿池中转代理（Rust 实现）。矿机连接 mhminer 的本地监听端口，mhminer 再连接上游矿池，在协议层转发并维护矿机会话、主备池切换与抽水通道。带 Web 管理后台，支持 Windows / Linux / macOS 开机自启部署。

> 闭源项目，不发布到 crates.io。

## 主要功能

- 多币种 / 多端口接入，主池与备用池按规则切换
- 按钱包配置伙伴抽水通道，矿场端（`client`）只开放 `_mhs_` 隧道币种
- Web 管理后台：总览、端口、矿机、会话、日志、系统设置
- 三平台安装脚本：开机自启、本地/远程双源、sha256 校验、版本门槛（同版本不重装）
- 自更新：后台一键更新；systemd 服务下原地替换二进制，不中断服务

## 在线一键安装

两种方式任选其一：**直接执行**（最省事）或**下载到本地再执行**（可先审阅脚本内容）。脚本都会从仓库发布源下载最新二进制、按 sha256 校验，并以 system/root 权限安装为开机自启服务。**必须以 root 或管理员身份运行**。

### 方法一：直接执行（复制即装）

Linux：

```bash
curl -fsSL https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-linux.sh | sudo bash
```

macOS：

```bash
curl -fsSL https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-macos.sh | sudo bash
```

Windows（以管理员身份打开 PowerShell）：

```powershell
iwr -useb https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-windows.ps1 | iex
```

Windows 的 `iex` 方式会进入中文交互向导，按提示选择即可；Linux/macOS 通过管道执行时不进向导，直接按默认配置安装。

### 方法二：下载到本地再执行（可先审阅脚本内容）

Linux：

```bash
curl -fsSL https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-linux.sh -o install-linux.sh
chmod +x install-linux.sh
sudo ./install-linux.sh
```

macOS：

```bash
curl -fsSL https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-macos.sh -o install-macos.sh
chmod +x install-macos.sh
sudo ./install-macos.sh
```

Windows（以管理员身份打开 PowerShell）：

```powershell
iwr -useb https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-windows.ps1 -OutFile install-windows.ps1
powershell -ExecutionPolicy Bypass -File .\install-windows.ps1
```

下载到本地后可用 `--yes`（Linux/macOS）或 `-Yes`（Windows）跳过交互向导全自动安装；也可把对应平台的二进制放到脚本同目录，用 `--source local` / `-SourceMode local` 完全离线安装。

在线安装走远程发布源（`auto` 模式），需要能访问 `raw.githubusercontent.com`，且仓库中存在 `dist/manifest.json` 与对应平台的二进制资产；**只上传脚本而没有 `dist/` 资产时，安装会因找不到可用源而退出**。若要离线安装或换用自己的发布源，见下面的“从仓库文件安装”与“安装源”小节。仓库地址变化时，把上面 URL 换成对应仓库的 `raw.githubusercontent.com/<用户>/<仓库>/main/scripts/...` 即可。

## 从仓库文件安装（开机自启）

安装器**只支持 system/root 权限**（开机自启）；用户登录后才启动的 user 权限已停用。必须以管理员或 root 运行，否则会提示后退出。

### Windows

以**管理员身份**打开 PowerShell，在仓库目录中执行：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows.ps1
```

更新与卸载：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows.ps1 -Action update
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows.ps1 -Action uninstall
```

### Linux

```bash
sudo ./scripts/install-linux.sh
```

更新：用新版本再次执行安装即可（版本不更高会跳过）。卸载：`sudo ./scripts/install-linux.sh --uninstall`。

### macOS

```bash
sudo bash ./scripts/install-macos.sh
```

更新：再次执行安装。卸载：`sudo bash ./scripts/install-macos.sh uninstall`。

### 交互向导

不带任何参数且当前是终端时，安装脚本会进入中文交互向导：选择操作、安装源、目录、运行形态，最后确认。想强制进入向导可加 `-Interactive`（Windows）或 `--interactive`（Linux/macOS）。

### 安装位置

| 平台 | 程序目录 | 数据文件 | 自启方式 |
|---|---|---|---|
| Linux | `/root/mhminer` | `/root/mhminer/mhdata` | systemd 系统 unit |
| macOS | `/Library/mhminer` | `/Library/mhminer/mhdata` | LaunchDaemon |
| Windows | `C:\mhminer` | `C:\mhminer\mhdata` | 计划任务（SYSTEM，开机触发） |

数据底座 `mhdata` 固定在程序同目录，首次启动自动建库。卸载只移除服务/任务定义，程序和数据文件保留。

### 安装源

三端都支持 `auto`（默认）、`local`、`remote`：

- `local`：只从安装脚本所在目录取二进制，完全离线
- `remote`：只从发布源下载 manifest 与二进制，按 sha256 校验
- `auto`：仅在远程版本严格高于本地时下载；版本相同、远程不可达或本地更新时用本地

示例：

```bash
sudo ./scripts/install-linux.sh --source local
```

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows.ps1 -SourceMode local
```

发布源可用 `--base` / `-Base` 或环境变量 `MHMINER_INSTALL_BASE` 覆盖；如果把仓库迁到自己的 GitHub，请指向自己仓库的 `dist` 目录，或把二进制放到脚本旁用 `local` 模式。

## 管理后台

启动后访问 `http://127.0.0.1:8888/`（实际端口以设置页为准）。默认账号密码 `admin/admin`，登录后请尽快修改。

查看当前凭据：

```powershell
C:\mhminer\mhminer.exe -show-credentials -data C:\mhminer\mhdata
```

```bash
sudo /root/mhminer/mhminer -show-credentials -data /root/mhminer/mhdata        # Linux
sudo /Library/mhminer/mhminer -show-credentials -data /Library/mhminer/mhdata  # macOS
```

> `-show-credentials` 会输出明文凭据，只在受信任的本机执行，不要外传输出。

## 常用命令

```text
mhminer                        前台启动服务（无参数）
mhminer -d                     Unix 显式后台运行；由 systemd/服务管理器托管时保持前台，不加 -d
mhminer -c                     矿场端形态：仅 _mhs_ 隧道币种
mhminer version                查看版本
mhminer -show-credentials      查看后台登录凭据
mhminer -export-config <路径>  在线导出整库快照
mhminer -import-config <路径>  在线导入迁移包
mhminer migrate --from <旧库> --to <新库>   从 Go 旧库一次性迁移
mhminer -h                     查看全部参数
```

`-data <路径>` 指定数据底座，默认取 exe 所在目录；也可用环境变量 `MHMINER_DATA`。全部配置都在数据底座里，通过后台设置页修改，不再使用 `config.yaml`。

## 从源码构建

需要 Rust 1.88+（edition 2024）。

```powershell
# Windows：windows-amd64 + linux-amd64 + linux-arm64
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\build-all.ps1
```

```bash
bash ./scripts/build-all.sh          # 当前主机平台
bash ./scripts/build-all.sh wsl      # Linux amd64/arm64 + macOS universal2
```

产物在 `dist/`，命名形如 `mhminer-windows-amd64-v0.1.0-<时间戳>.exe`。跨平台构建前请先阅读 `CONTEXT.md` 中的工具链说明。

## 更多文档

- [USER-MANUAL.md](USER-MANUAL.md)：最终用户完整使用手册
- `CONTRACT.md`：管理面接口契约
- `CONTEXT.md` / `MIGRATION.md`：实现背景与迁移进度
