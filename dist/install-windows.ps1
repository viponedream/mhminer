<#
.SYNOPSIS
    mhminer 安装/卸载（Windows）。注册为**开机启动的计划任务**，不依赖登录会话。

.DESCRIPTION
    对应 MIGRATION.md §12.3「服务化 = 脚本」的裁决：Go 版就是任务计划/服务脚本，
    Rust 版不引入进程内 SCM 代码，脚本原样复用。

    为什么用计划任务而不是 Windows 服务：
      - 服务（SCM）要求可应答 StartServiceCtrlDispatcher，否则启动即报 1053；
      - 计划任务能以 SYSTEM + 开机触发跑，行为等价，且不需要额外的服务包装代码；
      - 升级/卸载只涉及一个任务条目，运维看得见、改得动。

执行前提：Windows PowerShell、计划任务 Cmdlet 与 netsh 可用，并且当前会话为管理员。
    安装与卸载都先做管理员检查；程序以 SYSTEM、最高权限运行，因此只应安装可信二进制。
输入参数：InstallDir、DataDir、Source、Mode、Uninstall；Source 未给时从仓库 dist/ 自动发现 Windows amd64 产物。
输出：安装目录 exe、数据库目录、固定名计划任务、入/出防火墙规则，以及后台与状态查询提示。
权限与副作用：需要写程序/数据目录、注册 SYSTEM 开机任务、改防火墙并启动矿池代理；会开放该 exe 的入/出流量。
平台差异：仅适用于 Windows；形态通过任务启动参数定义，不写入数据库，也不调用 SCM 服务接口。
失败与回滚：没有事务式回滚；覆盖 exe、删除旧规则或停止旧任务后失败，可能留下部分安装状态。
幂等性：重装覆盖同名 exe、规则和任务；重复卸载跳过不存在的任务并删除固定规则。
安全边界：Source 只解析并复制，不校验 Authenticode 签名、哈希或版本；本脚本不下载、不发布、不升级自身。
卸载保留：不删除 InstallDir、DataDir 或数据库；防火墙规则按固定名删除，任务停止失败会被静默忽略。

.PARAMETER DataDir
    数据底座目录（默认 $env:ProgramData\mhminer）。库文件为 <DataDir>\mhdata。

.PARAMETER InstallDir
    程序目录（默认 C:\mhminer）。

.PARAMETER Source
    要安装的 mhminer.exe（默认取仓库 release 产物或当前目录）。

.PARAMETER Mode
    运行形态。`server`（默认）= 境外服务端；`client` = 矿场端（等价于加 `-c`，只允许
    `_mhs_` 隧道接入币种）。**矿场端必须显式选 client** —— 不带 `-c` 启动时，库里的
    `_mhs_` 端口会被形态纯净性门拒绝，表现为开机静默起不来。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1
    powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 -Mode client
    powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$InstallDir = "C:\mhminer",
    [string]$DataDir = (Join-Path $env:ProgramData "mhminer"),
    [string]$Source = "",
    [ValidateSet("server", "client")]
    [string]$Mode = "server",
    [switch]$Uninstall
)

# Cmdlet 错误视为终止式错误；netsh 等原生命令仍需结合其输出/退出码理解，不能把 Stop 当作全部失败检测。
$ErrorActionPreference = "Stop"
# 安装、升级、卸载共用同一任务名；任务名也是防火墙规则命名和状态查询的固定标识。
$TaskName = "mhminer"

# Fail 输出人工可读错误并立即以 1 退出当前 PowerShell 进程。
function Fail($msg) { Write-Host "错误: $msg" -ForegroundColor Red; exit 1 }

# 防火墙：按程序全路径放行（Go dist/install-windows.ps1:167-173 同款）。
# 先删后建使重装幂等，但删除到添加之间存在短暂无规则窗口；添加失败时旧规则已经不在。
# 刻意不用 LocalPort 端口规则 —— 全路径规则免弹窗、且精确对应本 exe，端口规则会误放行同机其它程序。
function EnsureFirewall {
    foreach ($n in @("mhminer-exe-in", "mhminer-exe-out")) {
        netsh advfirewall firewall delete rule name="$n" 2>$null | Out-Null
    }
    netsh advfirewall firewall add rule name="mhminer-exe-in"  dir=in  program="$exe" action=allow | Out-Null
    netsh advfirewall firewall add rule name="mhminer-exe-out" dir=out program="$exe" action=allow | Out-Null
    Write-Host "防火墙规则就位 (入+出)"
}

# 卸载只移除固定名规则，不枚举或删除其它程序的防火墙策略；重复删除不存在规则也视为可接受。
function RemoveFirewall {
    foreach ($n in @("mhminer-exe-in", "mhminer-exe-out")) {
        netsh advfirewall firewall delete rule name="$n" 2>$null | Out-Null
    }
}

# 需要管理员：注册 SYSTEM 计划任务、改防火墙，以及写可能受保护的程序目录。
# 即便自定义到用户可写目录，脚本仍统一要求管理员，因为 SYSTEM 任务与防火墙操作本身需要提升权限。
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Fail "请用管理员身份运行（注册计划任务需要）" }

if ($Uninstall) {
    # 卸载分支不使用 Source/InstallDir，也不会复制文件；Mode 的 ValidateSet 仍在进入分支前生效。
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        # 停止失败被静默忽略，随后仍删除任务定义；不等候任务状态，也不保证子进程已经全部退出。
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        # -Confirm:$false 跳过交互确认；任务定义删除后没有自动恢复旧任务的步骤。
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "已移除计划任务 $TaskName"
    } else {
        Write-Host "计划任务 $TaskName 不存在，跳过"
    }
    # 无论任务先前是否存在都尝试清理两条固定规则；规则删除错误被重定向丢弃。
    RemoveFirewall
    Write-Host "已移除防火墙规则"
    # 故意**不删**数据目录：卸载程序不等于销毁配置与凭据
    Write-Host "数据目录保留在 $DataDir（如需删除请手动处理）"
    exit 0
}

if (-not $Source) {
    # 编译产物统一在 dist\（scripts/build-windows.ps1 产出），不再退回 target/release。
    # 只接受 Windows amd64 命名，先收集带戳 exe 再收集无戳 exe；不按版本新旧做语义校验。
    $candidates = @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\dist') -File -Filter 'mhminer-windows-amd64-v*.exe' -ErrorAction SilentlyContinue)
    $candidates += @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\dist') -File -Filter 'mhminer-windows-amd64.exe' -ErrorAction SilentlyContinue)
    # 取枚举结果首项；若 dist/ 同时有多个版本，安装结果取决于 Get-ChildItem 的返回顺序。
    $Source = $candidates | Select-Object -First 1 -ExpandProperty FullName
    if (-not $Source) { Fail "找不到 dist\mhminer-windows-amd64-v*.exe，先运行 scripts\build-windows.ps1 或用 -Source 指定" }
}
# 相对 Source 以调用方当前目录为基准；Resolve-Path 同时把源路径固定为绝对路径。
$Source = (Resolve-Path $Source).Path

# 1) 目录：安装与数据目录可幂等创建，但 New-Item 不会迁移或修复其中的现有数据库。
New-Item -ItemType Directory -Force -Path $InstallDir, $DataDir | Out-Null
$exe = Join-Path $InstallDir "mhminer.exe"

# 2) 停旧实例再覆盖（运行中的 exe 不能覆盖，但安装期不是自更新，直接停更稳）。
# 只停止由本脚本命名任务启动的实例；停止错误被忽略，固定等待 800ms 也不是进程退出完成通知。
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 800
}
# -Force 覆盖旧 exe，但没有 .bak/回滚副本；若源与目标是同一文件或文件仍被占用，会在这里失败。
Copy-Item -Force $Source $exe
Write-Host "已安装: $exe"
# 只有复制成功后才改防火墙；规则按新 exe 全路径建立，不按端口或协议限制。
EnsureFirewall

# 3) 首次启动前先建库/迁移？——不自动猜：库里若还是 Go v13，服务会拒绝启动并打印提示。
#    这里只提示用户手动执行迁移，避免"安装脚本悄悄改了用户数据"。
$db = Join-Path $DataDir "mhdata"
if (-not (Test-Path $db)) {
    Write-Host "提示: 数据底座尚未建立（$db）。"
    Write-Host "     全新安装: 直接启动即自动建库（出厂账号 admin/admin，首登会强制改密）。"
    Write-Host "     从 Go 版迁移: 先运行  `"$exe`" migrate --from <旧 data> --to `"$db`""
}

# 4) 计划任务：SYSTEM / 开机启动 / 无时间限制 / 失败重启。
# 单文件启动形态：不带子命令（与 Go 版一致）；矿场端追加 -c（形态由启动参数定义，不落库）。
# 任务动作只传 -data 和可选 -c；不指定 HTTP 端口，实际监听配置以数据库/程序默认为准。
$modeArgs = if ($Mode -eq "client") { " -c" } else { "" }
# 数据库路径用双引号包围，允许其中包含空格；WorkingDirectory 使用安装目录。
$action = New-ScheduledTaskAction -Execute $exe -Argument "-data `"$db`"$modeArgs" -WorkingDirectory $InstallDir
# 开机触发不依赖任何交互登录；StartWhenAvailable 会补偿错过的开机启动。
$trigger = New-ScheduledTaskTrigger -AtStartup
# SYSTEM + ServiceAccount + Highest 是管理员权限的无人值守任务，不保存用户密码。
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
# 电池模式下仍运行/不停止；失败最多每分钟重启三次，ExecutionTimeLimit=0 表示不设置运行时限。
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero)
# -Force 覆盖同名任务的旧定义；注册成功前，旧任务已在复制阶段被停止，因此失败时不会自动恢复旧服务。
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
    -Settings $settings -Description "mhminer 矿池代理" -Force | Out-Null
Write-Host "已注册计划任务: $TaskName（SYSTEM，开机启动，形态=$Mode）"

# 注册后立即手动启动，不必等待下次开机；固定等待两秒只用于粗略观察，不检测任务状态或端口就绪。
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 2

# 5) 告诉用户从哪进后台（不打印口令：`-show-credentials` 才是唯一出口）。
# 所有命令都只是输出给操作者，脚本不会自动读取账号、探测 Web 端口或验证任务确实保持运行。
Write-Host ""
Write-Host "完成。后台地址: http://127.0.0.1:<web_port>/  （默认 8888，以设置页为准）"
Write-Host "查看账号口令: & `"$exe`" -show-credentials -data `"$db`""
Write-Host "查看运行状态: Get-ScheduledTask -TaskName $TaskName | Get-ScheduledTaskInfo"
Write-Host "卸载:         powershell -File scripts\install-windows.ps1 -Uninstall"
if ($Mode -eq "client") {
    Write-Host "形态:         矿场端（-c）—— 管理面币种仅 _mhs_，抽水入口已锁"
}
