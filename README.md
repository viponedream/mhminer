# mhminer

多币种矿池中转代理：矿机连接本机端口，程序连接上游矿池，转发 Stratum 协议并管理矿机会话。带 Web 管理后台，支持 Windows / Linux / macOS 安装为开机自启服务。

## 功能

- **统一接入**：为不同币种、算法或矿池提供本地端口，矿机只需连接本机。
- **会话维护**：自动处理矿机接入、难度下发、任务分发与份额回执。
- **主备池切换**：上游故障时自动切换到备用矿池，矿机无需改配置。
- **抽水通道**：按比例把份额分配给开发者或合作方通道，比例在后台设置。
- **Web 管理后台**：端口、币种、矿池、抽水与份额统计都在页面上配置和查看。
- **开机自启**：安装为系统服务，随机器启动。
- **配置备份**：整库快照可导出备份、导入迁移。

## 支持的币种

已登记 54 个币种、覆盖 19 种算法（SHA-256、Scrypt、KHeavyHash、X11、Equihash、EthHash / EtcHash、Octopus、KawPoW、RandomX、Blake3、BeamHash、Dynex、Verthash、FishHash、PearlHash、FiroPoW、Poseidon2 等）：

`btc` `bch` `bsv` `fb` `xec` `dgb` `nmc` `ppc` `ela` `maza` `sys` `ltc` `doge` `kyp` `kmd` `gael` `dash` `kas` `kls` `etc` `ethw` `xmr` `zeph` `qrl` `rvn` `cfx` `alph` `ckb` `ergo` `nexa` `zec` `prl` `firo` `flux` `dcr` `neox` `xna` `beam` `dnx` `vtc` `abel` `xel` `iron` `cas` `btgs` `fix` `qtc` `nito` `quai_sha256` `quai_scrypt` `quai_kawpow` `krgn_x11` `krgn_equihash` `krgn_kawpow`

另有 `relay`（纯转发）与 `_mhs_`（加密隧道接入）两个业务通道。添加端口时币种用上面的标识填写，不必纠结算法。

## 安装

### 在线一键安装

Linux（一行命令，自动进入交互向导）：

```bash
sudo bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-linux.sh)'
```

macOS：

```bash
curl -fsSL https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-macos.sh | sudo bash
```

Windows（以管理员身份打开 PowerShell）：

```powershell
iwr -useb https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-windows.ps1 | iex
```

Windows 普通用户（不需管理员，登录时启动）：

```powershell
iwr -useb https://raw.githubusercontent.com/viponedream/mhminer/main/scripts/install-windows-user.ps1 | iex
```

Linux 若用管道写法 `curl ... | sudo bash`，stdin 被占用会走默认配置、不进向导；macOS 加 `--yes` 同样免交互。也可先把脚本下载到本地审阅后再运行。

### 从仓库文件安装

在仓库目录执行：

```bash
sudo ./scripts/install-linux.sh       # Linux
sudo bash ./scripts/install-macos.sh  # macOS
```

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows.ps1        # 管理员版
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows-user.ps1   # 普通用户版
```

| 平台 | 程序目录 | 数据文件 |
|---|---|---|
| Linux | `/root/mhminer` | `/root/mhminer/mhdata` |
| macOS | `/Library/mhminer` | `/Library/mhminer/mhdata` |
| Windows | `C:\mhminer` | `C:\mhminer\mhdata` |

离线安装时把对应平台的二进制放到脚本同目录，加 `--source local`（Linux/macOS）或 `-SourceMode local`（Windows）。

### 更新与卸载

再次执行安装脚本即为更新；卸载会先停止后台并取消自启，再移除服务/任务定义。

```bash
sudo ./scripts/install-linux.sh --uninstall          # Linux
sudo bash ./scripts/install-macos.sh uninstall       # macOS
```

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows.ps1 -Action uninstall
powershell -ExecutionPolicy Bypass -File .\scripts\install-windows-user.ps1 -Action uninstall
```

Windows / Linux 卸载后程序和数据文件保留；macOS 脚本会删除安装目录。

## 管理后台

服务启动后访问 `http://127.0.0.1:8888/`（实际地址以设置页为准）。默认账号密码 `admin/admin`，登录后请尽快修改。

查看当前凭据（在本机执行，输出为明文，不要外传）：

```bash
sudo /root/mhminer/mhminer -show-credentials        # Linux
sudo /Library/mhminer/mhminer -show-credentials      # macOS
```

```powershell
C:\mhminer\mhminer.exe -show-credentials
```

## 常用命令

```text
mhminer                        前台启动服务（无参数）
mhminer -d                     后台运行（Unix；由 systemd 等托管时保持前台）
mhminer -start                 后台启动（已运行则不重复启动）
mhminer -stop                  停止后台实例
mhminer -c                     矿场端形态：仅 _mhs_ 隧道接入币种
mhminer version                查看版本
mhminer -show-credentials      查看后台登录凭据
mhminer -export-config <路径>  导出整库快照
mhminer -import-config <路径>  导入迁移包
mhminer -h                     查看全部参数
```

一切设置都在后台页面修改，配置保存在程序同目录的 `mhdata`。旧格式数据库不支持，需要从旧库迁移请先查看 [USER-MANUAL.md](USER-MANUAL.md) 第 7 章。

更多说明见 [USER-MANUAL.md](USER-MANUAL.md)（安装、配置、运维、FAQ）；开发者资料见 `DEVELOPMENT.md`。
