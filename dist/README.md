# mhminer

矿工之家矿池中转抽水代理。


## 功能优势

- **0磨损**：BTC 同池抽水可做到 0 磨损，其它币种按算法优化到极低磨损。
- **MHS 矿场本地加密**：服务端与加密隧道分开部署，矿场端经加密隧道回连服务端，抗挖矿检测。
- **统一接入**：为不同币种、算法或矿池提供本地端口，矿机只需连接本机。
- **主备池切换**：上游故障时自动切换到备用矿池，矿机无需改配置。
- **Web 管理后台**：端口、币种、矿池、抽水与份额统计都在页面上配置和查看。
- **开机自启**：安装为系统服务，随机器启动。
- **配置备份**：整库快照可导出备份、导入迁移。
- **软件定制**：可定制。



## 支持的币种

共登记 57 项：55 个真实币种，外加 RELAY / MHS 两个专用通道标识（RELAY 表示纯转发、不抽水；MHS 表示加密隧道，用于本地矿场端）。
算法共 20 项登记值：19 种真实算法（SHA-256、Scrypt、KHeavyHash、X11、Equihash、EthHash / EtcHash、Octopus、KawPoW、RandomX、Blake3、BeamHash、Dynex、Verthash、FishHash、PearlHash、FiroPoW、Poseidon2、nebhash）外加 1 个转发通道伪算法。

`btc` `bch` `bsv` `fb` `xec` `dgb` `nmc` `ppc` `ela` `maza` `sys` `ltc` `doge` `kyp` `kmd` `gael` `dash` `kas` `kls` `etc` `ethw` `xmr` `zeph` `qrl` `rvn` `cfx` `alph` `ckb` `ergo` `nexa` `zec` `prl` `firo` `flux` `dcr` `neox` `xna` `beam` `dnx` `vtc` `abel` `xel` `iron` `cas` `btgs` `fix` `qtc` `nito` `quai_sha256` `quai_scrypt` `quai_kawpow` `krgn_x11` `krgn_equihash` `krgn_kawpow` `neb`

已知限制（可能随矿池策略变化）：PRL 珍珠币大部分矿池可以正常转发，`pearlhash.xyz` 目前无法转发，请以实测为准。


## MHS 矿场本地加密

抽水中转（服务端）部署在境外，MHS 加密隧道（矿场端）部署在矿场局域网。矿场端只需连接境外服务端，矿机再连接矿场端或直连服务端。

以服务方式安装时请选择形态：

- Linux：`--mode client`（矿场端）/ 默认 `server`（服务端）
- macOS：`farm`（矿场端）/ `server`（服务端）
- Windows：`-Mode client`（矿场端）/ `-Mode server`（服务端）

手动前台运行时：

1. 矿场端在矿场局域网内运行，矿池填境外 mhminer 服务端：

```bash
mhminer -c
```

2. 境外服务端一般作为后台服务运行，矿池填真实矿池：

```bash
mhminer
```

3. 矿机接入：需要抗挖矿检测时填矿场端 MHS 隧道端口，普通情况也可直连境外服务端端口。




## 安装

### 在线一键安装

Linux：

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


### 从仓库文件安装

在仓库目录执行：

```bash
sudo ./install-linux.sh       # Linux
sudo bash ./install-macos.sh  # macOS
```

```powershell
powershell -ExecutionPolicy Bypass -File .\install-windows.ps1        # 管理员版
powershell -ExecutionPolicy Bypass -File .\install-windows-user.ps1   # 普通用户版
```

| 平台      | 程序目录               | 数据文件                      |
| ------- | ------------------ | ------------------------- |
| Linux   | `/root/mhminer`    | `/root/mhminer/mhdata`    |
| macOS   | `/Library/mhminer` | `/Library/mhminer/mhdata` |
| Windows | `C:\mhminer`       | `C:\mhminer\mhdata`       |

离线安装时把对应平台的二进制放到脚本同目录，加 `--source local`（Linux/macOS）或 `-SourceMode local`（Windows）。

### 更新与卸载

Linux / macOS：直接再次执行安装脚本即为更新（macOS 请沿用原来的 `server` / `farm` 形态）。

Windows：已安装任务时不会自动更新。请显式使用 `-Action update`（只替换二进制，且需与已安装时的 `-InstallDir` 一致）；重装请先 `-Action uninstall` 再安装。

```bash
sudo ./install-linux.sh --uninstall          # Linux
sudo bash ./install-macos.sh uninstall       # macOS
```

```powershell
powershell -ExecutionPolicy Bypass -File .\install-windows.ps1 -Action update
powershell -ExecutionPolicy Bypass -File .\install-windows-user.ps1 -Action update
```

```powershell
powershell -ExecutionPolicy Bypass -File .\install-windows.ps1 -Action uninstall
powershell -ExecutionPolicy Bypass -File .\install-windows-user.ps1 -Action uninstall
```

四个平台的卸载都只停止后台、取消自启并移除服务/任务定义，程序目录和数据文件均保留；需要彻底清理时请自行处理安装目录。


## 管理后台

服务启动后访问 `http://实际ip:8888/`（端口可在设置页修改；若开启 HTTPS 则使用 `https://...`）。默认账号密码 `admin/admin`，登录后请尽快修改。

查看当前密码：

```bash
sudo /root/mhminer/mhminer -show-credentials        # Linux
sudo /Library/mhminer/mhminer -show-credentials      # macOS
```

```powershell
C:\mhminer\mhminer.exe -show-credentials
```

以上路径为默认安装目录；若安装时指定了 `--dir` / `-InstallDir` / `-data`，请换成实际路径。


## 常用命令

```text
mhminer                        前台启动服务（无参数）
mhminer -d                     后台运行（Unix；由 systemd 等托管时保持前台）
mhminer -start                 后台启动（已运行则不重复启动）
mhminer -stop                  停止后台实例
mhminer -c                     本地加密矿场端形态：仅 MHS 隧道接入
                              （默认起管理面但不弹窗；想弹控制台加 -start-web）
mhminer version                查看版本
mhminer -show-credentials      查看后台登录凭据
mhminer -export-config <路径>  导出整库快照
mhminer -import-config <路径>  导入迁移包
mhminer -h                     查看全部参数
```

高级参数：

```text
mhminer -data <路径>            指定数据文件（默认程序同目录下的 mhdata）
mhminer -force-web              本次强制开启管理面（应急恢复，不改配置）
mhminer -web-enable on|off      持久开关管理面（下次启动生效）
mhminer serve                   与无参数等价
mhminer -import-config <包> -api <url> -u <用户:密码>  导入到远程实例
```

`-export-config` 的目标文件须不存在；`-import-config` 会把迁移包提交给正在运行的实例。

一切设置都在后台页面修改，配置保存在程序同目录的 `mhdata`。
