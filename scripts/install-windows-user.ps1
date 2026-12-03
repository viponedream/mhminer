<#
.SYNOPSIS
    mhminer 安装 / 更新 / 卸载（Windows，普通用户版：当前用户登录启动，DEV-379）。

.DESCRIPTION
    与 install-windows.ps1 的唯一区别：那版要求管理员（SYSTEM + 开机触发 + 防火墙规则），
    本版普通用户即可运行（当前用户 + 登录触发，不修改防火墙）。安装目录、动作、
    三方版本预检、向导与安装源逻辑完全相同，默认目录仍是 C:\mhminer。

    登录启动是普通用户的固有限制：Windows 计划在无人登录时不存在用户会话，
    纯用户身份的开机自启需要保存密码或自动登录，本脚本不采用这两种方式。
    要真正开机即启（不依赖登录），请以管理员身份运行 install-windows.ps1。

    对应 MIGRATION.md §12.3「服务化 = 脚本」的裁决：Go 版就是任务计划/服务脚本，
    Rust 版不引入进程内 SCM 代码，脚本原样复用。

    为什么用计划任务而不是 Windows 服务：
      - 服务（SCM）要求可应答 StartServiceCtrlDispatcher，否则启动即报 1053；
      - 普通用户：当前用户 + 登录触发，无需管理员，也不提权；
      - 升级/卸载只涉及一个任务条目，运维看得见、改得动。

动作（DEV-366）：
    install   = 完整部署：建目录 → 选源 → 停旧实例 → 替换 exe → 注册当前用户登录任务 → 启动。
    update    = 只更新二进制：要求已存在同一 InstallDir 的任务，停任务 → 替换 exe → 启动；
                不重注册任务（避免不必要的任务空窗）。
    uninstall = 移除任务；保留程序目录和数据文件；不修改防火墙规则。

执行前提：Windows PS 与计划任务 Cmdlet 可用，普通用户即可运行，不需要管理员。
    -Scope auto（默认）/ user 解析为当前用户登录任务；-Scope system 提示改用管理员版脚本。
    默认目录 C:\mhminer 需要当前用户有写权限；无权限时给出 icacls 授权指引，不静默改目录。
    只应安装可信二进制。
输入参数：Action、Scope、InstallDir、Source、SourceMode、Base、Mode、DryRun、Uninstall（兼容旧用法）、Interactive、Yes。
    Source 是显式 exe 路径（旧用法，优先级最高）；SourceMode 选 auto|local|remote（默认 auto）：
    local 只取脚本目录里的 exe；remote 只从 manifest 发布源下载；auto 在远程不可达/版本相同/本地更新时用本地。
输出：安装目录 exe、同目录 mhdata 数据库、当前用户登录触发的计划任务；不增删防火墙规则。
权限与副作用：普通用户写程序目录并注册当前用户任务；不提权、不改防火墙。
平台差异：仅适用于 Windows；形态通过任务启动参数定义，不写入数据库，也不调用 SCM 服务接口。
失败与回滚：没有事务式回滚；覆盖 exe 或停止旧任务后失败，可能留下部分安装状态。
幂等性：install 覆盖同名 exe 和任务；update 只换 exe；重复卸载跳过不存在的任务。
安全边界：远程包按 manifest 的 SHA256 校验（不匹配绝不安装）；本地包若同目录有 manifest 也会校验。
    不校验 Authenticode 签名；本脚本不下载发布清单以外的文件、不发布、不升级自身。
卸载保留：不删除 InstallDir 或数据库；不触碰防火墙规则；任务停止失败会被静默忽略。

.PARAMETER Action
    install（默认）/ update / uninstall。update 要求已有同一 -InstallDir 的计划任务。

.PARAMETER InstallDir
    程序目录，也是数据底座所在目录：库文件固定为 <InstallDir>\mhdata，程序首启自建库。
    未指定时一律 C:\mhminer（与管理员版相同）；可用 -InstallDir 覆盖。
    普通用户需对该目录有写权限；无权限时脚本给出 icacls 授权指引，不静默换目录。

.PARAMETER Source
    要安装的 mhminer.exe（显式路径优先；未给时由 SourceMode 决定本地/远程来源）。

.PARAMETER SourceMode
    安装源策略：auto（默认，远程优先）+ 本地兜底；local 只用脚本目录内的 exe；remote 只从 Base 下载。

.PARAMETER Base
    远程发布源基址（默认 https://raw.githubusercontent.com/viponedream/mhminer/main/dist，
    可由 $env:MHMINER_INSTALL_BASE 覆盖）。只在 SourceMode 为 auto/remote 时使用。

.PARAMETER Scope
    auto（默认）/ user 都解析为当前用户 + 登录触发；显式 system 会提示改用管理员版脚本。
    向导不再询问安装权限，固定 user；参数名 -Scope 保留以兼容脚本化调用。

.PARAMETER Interactive
    强制进入交互向导；即使同时给了其它参数。不带任何参数且 stdin 是终端时会自动进入向导。

.PARAMETER Yes
    全部使用默认值且不提示，便于自动化脚本；非交互环境未给参数时也按默认值执行。

.PARAMETER DryRun
    只解析安装源、校验 SHA256 并打印动作与来源，不安装、不注册任务、不改防火墙。

.PARAMETER Mode
    运行形态。`server`（默认）= 境外服务端；`client` = 矿场端（等价于加 `-c`，只允许
    `_mhs_` 隧道接入币种）。**矿场端必须显式选 client** —— 不带 `-c` 启动时，库里的
    `_mhs_` 端口会被形态纯净性门拒绝，表现为登录后静默起不来。

.PARAMETER Uninstall
    旧开关，等价于 -Action uninstall；与 -Action 同时给时以 -Uninstall 为准。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1 -Action update
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1 -Action uninstall
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1 -SourceMode local
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1 -InstallDir D:\mhminer -Mode client
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1 -DryRun
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1             # 无参数 → 交互向导
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1 -Interactive
    powershell -ExecutionPolicy Bypass -File scripts\install-windows-user.ps1 -Yes
#>
[CmdletBinding()]
param(
    [ValidateSet("install", "update", "uninstall")]
    [string]$Action = "install",
    [ValidateSet("auto", "system", "user")]
    [string]$Scope = "auto",
    [string]$InstallDir = "",
    [string]$Source = "",
    [ValidateSet("server", "client")]
    [string]$Mode = "server",
    [ValidateSet("auto", "local", "remote")]
    [string]$SourceMode = "auto",
    [string]$Base = "",
    [switch]$DryRun,
    [switch]$Uninstall,
    [switch]$Interactive,
    [switch]$Yes
)

# Cmdlet 错误视为终止式错误；本脚本不调用 netsh，不涉及原生命令退出码判定。
$ErrorActionPreference = "Stop"
# 安装、升级、卸载共用同一任务名（与管理员版相同，两套脚本是互斥安装方式）。
$TaskName = "mhminer"
# DEV-366：旧 -Uninstall 开关保留，行为与新 -Action uninstall 完全一致。
if ($Uninstall) { $Action = "uninstall" }
# Fail 输出人工可读错误并立即以 1 退出当前 PS 进程。
function Fail($msg) { Write-Host "错误: $msg" -ForegroundColor Red; exit 1 }

# DEV-368/371：权限与发布基址提前计算，供权限解析和交互向导共用。
$explicitParams = @($PSBoundParameters.Keys | Where-Object { $_ -notin @("Interactive", "Yes") })
$hadParams = $explicitParams.Count -gt 0
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
# 解析发布基址：参数 > 环境变量 > 默认（与 version.rs::DEFAULT_RELEASE_BASE 同一地址）。
$baseUrl = $Base
if (-not $baseUrl) { $baseUrl = $env:MHMINER_INSTALL_BASE }
if (-not $baseUrl) { $baseUrl = "https://raw.githubusercontent.com/viponedream/mhminer/main/dist" }
$baseUrl = $baseUrl.TrimEnd("/")

# DEV-373：任务定义先读一次；权限、目录与派生路径统一在向导结束后解析，
# 避免向导里改了目录但 $db/$exe 仍是旧值。
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
# DEV-379：任务名与管理员版相同，避免两套形态并存。若已有 SYSTEM 开机任务，
# 普通用户既不能读取其主体也无法安全改写，直接指引改用管理员版维护。
if ($task -and $task.Principal) {
    $taskUser = [string]$task.Principal.UserId
    if ($taskUser -eq "SYSTEM" -or $taskUser -eq "S-1-5-18") {
        Fail "检测到管理员版 SYSTEM 开机任务 $TaskName；请用管理员身份运行 install-windows.ps1 维护或卸载"
    }
}

# ---- DEV-371：交互向导（无参数且连接终端时自动触发） ----
function Read-Prompt([string]$Label, [string]$Default) {
    $suffix = if ($Default) { " [$Default]" } else { "" }
    $ans = Read-Host "$Label$suffix"
    if ([string]::IsNullOrWhiteSpace($ans)) { return $Default }
    return $ans
}

function Choose-Prompt([string]$Label, [string]$Default, [string[]]$Choices, [string[]]$Labels) {
    if ($null -eq $Labels -or $Labels.Count -eq 0) { $Labels = $Choices }
    $display = @()
    $i = 1
    foreach ($c in $Choices) { $display += "$i`:$($Labels[$i - 1])"; $i++ }
    $defIndex = [array]::IndexOf($Choices, $Default)
    if ($defIndex -lt 0) { $defIndex = 0 }
    $defDisplay = "$($defIndex + 1):$($Labels[$defIndex])"
    while ($true) {
        $ans = (Read-Prompt "$Label ($($display -join ' | '))" $defDisplay).Trim()
        if ([string]::IsNullOrWhiteSpace($ans) -or $ans -eq $defDisplay) { return $Default }
        $ans = $ans.ToLowerInvariant()
        if ($ans -match '^[0-9]+$') {
            $idx = [int]$ans
            if ($idx -ge 1 -and $idx -le $Choices.Count) { return $Choices[($idx - 1)] }
        }
        if ($ans -match '^[0-9]+:(.*)$') { $ans = $Matches[1].Trim() }
        if ($Choices -contains $ans) { return $ans }
        $labelIndex = [array]::IndexOf($Labels, $ans)
        if ($labelIndex -ge 0) { return $Choices[$labelIndex] }
        Write-Host "请输入数字 1-$($Choices.Count)、中文或英文名称：$($display -join ' | ')" -ForegroundColor Yellow
    }
}

function Confirm-Prompt([string]$Label, [bool]$Default) {
    $def = if ($Default) { "yes" } else { "no" }
    return ((Choose-Prompt $Label $def @("yes", "no") @("是", "否")) -eq "yes")
}

function Run-Wizard {
    Write-Host "== mhminer Windows 安装向导（普通用户版，当前用户登录启动）=="
    $script:Action = Choose-Prompt "操作" "install" @("install", "update", "uninstall") @("安装", "更新", "卸载")
    if ($Action -eq "uninstall") {
        $script:Scope = "user"
        $script:SourceMode = "auto"
    } else {
        $script:Scope = "user"
        # DEV-377：源策略固定 auto（先远程、版本不更高或不可达时用脚本目录的本地包），向导不再询问。
        $script:SourceMode = "auto"

        $defDir = $InstallDir
        if (-not $defDir) { $defDir = "C:\mhminer" }
        $ans = Read-Prompt "安装目录" $defDir
        if ($ans) { $script:InstallDir = $ans }
        if ($Action -eq "install") {
            $script:Mode = Choose-Prompt "运行形态" "server" @("server", "client") @("服务端", "矿场端")
        }
    }

    if ($Action -eq "uninstall" -and $task -and $task.Actions.Count -gt 0 -and $task.Actions[0].Execute) {
        $script:InstallDir = Split-Path -Parent $task.Actions[0].Execute
    }
    Write-Host "配置: 操作=$Action 权限=user 源=$SourceMode 目录=$InstallDir 形态=$Mode"
    if (-not (Confirm-Prompt "按以上配置继续" $true)) {
        Write-Host "已取消"
        exit 0
    }
}

$stdinRedirected = $false
try { $stdinRedirected = [Console]::IsInputRedirected } catch { $stdinRedirected = $false }
if ($Interactive -or (-not $hadParams -and -not $Yes -and -not $stdinRedirected)) {
    Run-Wizard
} elseif (-not $hadParams -and $stdinRedirected) {
    Write-Host "提示: 非交互环境且未给参数，使用默认配置（-Interactive 可强制向导）"
}

# DEV-373：向导结束后统一解析权限与派生路径。卸载/更新优先从已有任务反推目录。
if (($Action -eq "uninstall" -or $Action -eq "update") -and $task -and $task.Actions.Count -gt 0) {
    $taskExe = $task.Actions[0].Execute
    if ($taskExe -and -not $explicitParams.Contains("InstallDir")) {
        $InstallDir = Split-Path -Parent $taskExe
    }
}
# DEV-379：普通用户版固定 user 权限。显式 system 指引到管理员版；不需要管理员身份。
if ($Scope -eq "system") {
    Fail "普通用户版不支持 system 权限；要开机自启请以管理员身份运行 install-windows.ps1"
}
$effectiveScope = "user"
if (-not $InstallDir) { $InstallDir = "C:\mhminer" }
$db = Join-Path $InstallDir "mhdata"
$exe = Join-Path $InstallDir "mhminer.exe"
Write-Host "安装权限: $effectiveScope（普通用户 $currentUser，登录启动）"

# DEV-379：普通用户不能改系统防火墙规则，本脚本完全不调用 netsh。
# 需要放行时由管理员运行 install-windows.ps1，或由系统策略统一配置。
function EnsureFirewall {
    Write-Host "防火墙规则: 未修改（普通用户版不配置防火墙）" -ForegroundColor Yellow
}

# 卸载不动防火墙：避免普通用户误删管理员版建立的规则。
function RemoveFirewall {
    Write-Host "防火墙规则: 未修改（普通用户版不配置防火墙）" -ForegroundColor Yellow
}

# DEV-394：install/update 都要确认自启健康；版本不更高而跳过二进制替换时也要调用。
# 检查任务是否存在、是否启用、动作是否指向本安装目录 exe、是否带触发器；不满足就按本脚本口径重建。
function Ensure-MhminerTask {
    $cur = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $healthy = $false
    if ($cur) {
        $exeOk = ($cur.Actions.Count -gt 0 -and $cur.Actions[0].Execute -and
            ([System.IO.Path]::GetFullPath($cur.Actions[0].Execute) -ieq [System.IO.Path]::GetFullPath($exe)))
        $enabled = ($cur.State -ne "Disabled")
        $triggerOk = ($cur.Triggers.Count -gt 0)
        # DEV-401：形态也要核对，避免从 client 切回 server 时沿用旧任务的 -c。
        $wantArgs = if ($Mode -eq "client") { "-c" } else { "" }
        $argsNow = if ($cur.Actions.Count -gt 0) { [string]$cur.Actions[0].Arguments } else { "" }
        $argOk = ($argsNow.Trim() -eq $wantArgs)
        $healthy = $exeOk -and $enabled -and $triggerOk -and $argOk
    }
    if ($healthy) {
        Enable-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Out-Null
        Write-Host "登录自启: 已就位（$TaskName，当前用户登录触发）"
        return
    }

    # DEV-401：New-ScheduledTaskAction 的 -Argument 拒绝空串；服务端形态必须整个省略。
    if ($Mode -eq "client") {
        $actionObj = New-ScheduledTaskAction -Execute $exe -Argument "-c" -WorkingDirectory $InstallDir
    } else {
        $actionObj = New-ScheduledTaskAction -Execute $exe -WorkingDirectory $InstallDir
    }
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
    $principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskName $TaskName -Action $actionObj -Trigger $trigger -Principal $principal `
        -Settings $settings -Description "mhminer 矿池代理（当前用户登录启动）" -Force | Out-Null
    Write-Host "已检查并恢复登录自启: $TaskName（$currentUser，登录启动，形态=$Mode）"
}

# DEV-393：卸载必须先停后台并取消登录自启，再删任务定义。
# 只处理安装目录下这一份 exe，避免误杀用户手工启动的同名程序。
function Get-MhminerProcesses {
    $target = [System.IO.Path]::GetFullPath($exe)
    $found = @()
    try {
        $found = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'mhminer.exe'" -ErrorAction Stop |
            Where-Object {
                $_.ExecutablePath -and
                ([System.IO.Path]::GetFullPath($_.ExecutablePath) -ieq $target)
            })
    } catch {
        $found = @(Get-Process -Name "mhminer" -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and ([System.IO.Path]::GetFullPath($_.Path) -ieq $target) })
    }
    return $found
}

function Stop-MhminerTaskAndProcesses {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        # 先禁触发器，防止 Stop 之后又被任务计划重新拉起。
        Disable-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Out-Null
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        for ($i = 0; $i -lt 40; $i++) {
            $cur = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            if (-not $cur -or $cur.State -ne "Running") { break }
            Start-Sleep -Milliseconds 250
        }
    }
    # 任务状态不是 Running 不代表子进程一定退出，按 exe 绝对路径兜底。
    foreach ($p in @(Get-MhminerProcesses)) {
        $pidValue = if ($p.PSObject.Properties.Match("ProcessId").Count -gt 0) { $p.ProcessId } else { $p.Id }
        Stop-Process -Id $pidValue -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 500
    return @(Get-MhminerProcesses).Count
}

# DEV-365：版本拆解与比较（vX.Y.Z-<12位戳>）。缺戳/异常戳按 0，比较按四段整数逐项进行。
function Get-VersionFromName([string]$name) {
    $v = [pscustomobject]@{ Major = 0; Minor = 0; Patch = 0; Stamp = [int64]0; Text = "v0.0.0-0" }
    if ($name -match '-v(\d+)\.(\d+)\.(\d+)-(\d{12})') {
        $v.Major = [int]$Matches[1]
        $v.Minor = [int]$Matches[2]
        $v.Patch = [int]$Matches[3]
        $v.Stamp = [int64]$Matches[4]
        $v.Text = "v$($Matches[1]).$($Matches[2]).$($Matches[3])-$($Matches[4])"
    }
    return $v
}

# DEV-367：读取已安装/运行中 exe 的版本；文件缺失或执行失败按最低版本处理。
function Get-InstalledVersion([string]$path) {
    $fallback = Get-VersionFromName ""
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $fallback }
    try {
        $out = (& $path version 2>&1 | Out-String)
        $token = @($out -split " ") | Where-Object { $_ -like "v*-*" } | Select-Object -First 1
        if ($token) { return (Get-VersionFromName ("-" + $token)) }
    } catch {
        Write-Host "提示: 无法读取已安装版本，按最低版本处理（$($_.Exception.Message)）" -ForegroundColor Yellow
    }
    return $fallback
}

function Test-VersionGt($a, $b) {
    foreach ($k in @("Major", "Minor", "Patch", "Stamp")) {
        if ([int64]$a.$k -gt [int64]$b.$k) { return $true }
        if ([int64]$a.$k -lt [int64]$b.$k) { return $false }
    }
    return $false
}

# DEV-380：install 前检测本机已有安装，防止重复运行或覆盖另一种权限形态。
# 判据：存在同名计划任务即视为已安装；仅有 exe 残留（任务已删）时允许修复式重装。
# 更新走 -Action update，重装走 -Action uninstall 后 install；本检查在源解析和下载之前。
function Assert-NotAlreadyInstalled {
    if ($Action -ne "install" -or -not $task) { return }

    $existingExe = ""
    if ($task.Actions.Count -gt 0) { $existingExe = [string]$task.Actions[0].Execute }
    $taskUser = if ($task.Principal) { [string]$task.Principal.UserId } else { "" }
    $installedScope = if ($taskUser -eq "SYSTEM" -or $taskUser -eq "S-1-5-18") { "system" } else { "user" }
    $installedVer = if ($existingExe) { Get-InstalledVersion $existingExe } else { Get-VersionFromName "" }

    if ($installedScope -ne $effectiveScope) {
        Fail "检测到已安装 $installedScope 形态（$existingExe，版本 $($installedVer.Text)）；本脚本为 $effectiveScope 形态，为防止重复安装已退出。请用对应脚本维护，或先卸载（-Action uninstall）"
    }
    Fail "检测到已安装任务 $TaskName（$existingExe，版本 $($installedVer.Text)）；为防止重复运行已退出。更新请用 -Action update，重装请先 -Action uninstall"
}

# 按 SourceMode 选出最终二进制；返回 Path/Version/SourceText/Verify/Temp。
function Resolve-Source {
    param([string]$mode, [string]$url, [string]$explicit, $installedVer)

    if ($explicit) {
        if (-not (Test-Path -LiteralPath $explicit -PathType Leaf)) { Fail "找不到指定的可执行文件: $explicit" }
        $full = (Resolve-Path -LiteralPath $explicit).Path
        return [pscustomobject]@{
            Path = $full; Version = (Get-VersionFromName (Split-Path -Leaf $full))
            SourceText = "explicit(-Source)"; Verify = "未校验哈希（本地文件）"; Temp = $null
        }
    }

    # 1) 本地：只认脚本所在目录（不是调用方 CWD），取版本最高的 Windows amd64 产物。
    $localBest = $null
    $localVer = Get-VersionFromName ""
    if ($mode -ne "remote") {
        $files = @(Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter 'mhminer-windows-amd64-v*.exe' -ErrorAction SilentlyContinue)
        $files += @(Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter 'mhminer-windows-amd64.exe' -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            $v = Get-VersionFromName $f.Name
            if (-not $localBest -or (Test-VersionGt $v $localVer)) { $localBest = $f; $localVer = $v }
        }
    }

    # 2) 远程：manifest 可达时取 windows-amd64 资产名 + sha256；不可达只提示，不阻断。
    $remote = $null
    if ($mode -ne "local") {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $resp = Invoke-WebRequest -Uri "$url/manifest.json" -TimeoutSec 30 -UseBasicParsing
            # HTTP 响应 Content 是字符串；file:// 基址（本地 dist 目录）在 PS 5.1 下给的是 byte[]。
            $content = $resp.Content
            if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
            $man = $content | ConvertFrom-Json
            $assetProp = $man.assets.PSObject.Properties["windows-amd64"]
            if ($assetProp -and $assetProp.Value.name -and $assetProp.Value.sha256) {
                $remote = [pscustomobject]@{
                    Name = [string]$assetProp.Value.name
                    Sha = ([string]$assetProp.Value.sha256).ToLowerInvariant()
                    Version = (Get-VersionFromName ([string]$assetProp.Value.name))
                }
            }
        } catch {
            Write-Host "提示: 远程清单不可用（$url/manifest.json），改用本地安装源" -ForegroundColor Yellow
        }
    }

    # DEV-378：三方预检——候选版本（远程/脚本目录取最高）不高于已安装版本时直接退出，
    # 此时尚未下载任何二进制，避免“下载完才发现版本相同”。
    Write-Host "已安装版本:   $($installedVer.Text)  ($exe)"
    Write-Host "脚本目录版本: $($localVer.Text)  ($PSScriptRoot)"
    if ($remote) { Write-Host "远程版本:     $($remote.Version.Text)  ($url/manifest.json)" }
    else { Write-Host "远程版本:     不可用  ($url/manifest.json)" }
    $candidate = if ($remote -and (-not $localBest -or (Test-VersionGt $remote.Version $localVer))) { $remote.Version } else { $localVer }
    if ($candidate -and -not (Test-VersionGt $candidate $installedVer)) {
        Write-Host "当前版本不低于候选版本（$($installedVer.Text) >= $($candidate.Text)），跳过 $Action（未下载二进制）" -ForegroundColor Yellow
        return $null
    }

    # 3) 决策：远程更新（或无本地）→ 下载校验；相同/不可达/本地更新 → 用本地。
    $chosen = $null
    if ($remote -and (-not $localBest -or (Test-VersionGt $remote.Version $localVer))) {
        $tmp = [IO.Path]::GetTempFileName()
        try {
            Invoke-WebRequest -Uri "$url/$($remote.Name)" -OutFile $tmp -TimeoutSec 180 -UseBasicParsing
            $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash.ToLowerInvariant()
            if ($got -ne $remote.Sha) { throw "sha256 不符（期望 $($remote.Sha)，实得 $got）" }
            $chosen = [pscustomobject]@{
                Path = $tmp; Version = $remote.Version; SourceText = "remote($url)"
                Verify = "sha256 已校验（远程清单）"; Temp = $tmp
            }
        } catch {
            Write-Host "警告: 远程资产不可用（$($_.Exception.Message)），不安装远程包" -ForegroundColor Yellow
            if ($mode -eq "remote" -or -not $localBest) { Fail "无可用安装源（远程源不可用）" }
        }
    }

    if (-not $chosen) {
        if (-not $localBest) { Fail "无可用安装源：请把 mhminer-windows-amd64-v*.exe 放到 $PSScriptRoot，或用 -Source 指定 / 修复远程源" }
        $verify = "未校验哈希（本地文件）"
        $localManifest = Join-Path $PSScriptRoot "manifest.json"
        if (Test-Path -LiteralPath $localManifest -PathType Leaf) {
            try {
                $lm = Get-Content -LiteralPath $localManifest -Raw | ConvertFrom-Json
                $lp = $lm.assets.PSObject.Properties["windows-amd64"]
                if ($lp -and $lp.Value.name -eq $localBest.Name) {
                    $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $localBest.FullName).Hash.ToLowerInvariant()
                    if ($got -ne ([string]$lp.Value.sha256).ToLowerInvariant()) { Fail "本地二进制 sha256 与同目录 manifest 不符" }
                    $verify = "sha256 已校验（本地清单）"
                }
            } catch { Fail "本地清单校验失败: $($_.Exception.Message)" }
        }
        $chosen = [pscustomobject]@{
            Path = $localBest.FullName; Version = $localVer
            SourceText = "local($PSScriptRoot)"; Verify = $verify; Temp = $null
        }
    }
    return $chosen
}

# --DryRun 不要求管理员：只做解析与校验，调用方可以先确认会装哪个来源。
if ($DryRun -and $Action -eq "uninstall") {
    Write-Host "动作:    uninstall"
    Write-Host "安装权限: $effectiveScope"
    Write-Host "程序目录: $InstallDir"
    Write-Host "dry-run: 将停止后台、取消登录自启并移除计划任务 $TaskName，不改防火墙（保留 $InstallDir 及其中数据）"
    exit 0
}
if ($DryRun) {
    Assert-NotAlreadyInstalled
    $installedVer = Get-InstalledVersion $exe
    $resolved = Resolve-Source $SourceMode $baseUrl $Source $installedVer
    if (-not $resolved) {
        Write-Host "dry-run: 版本不更高，跳过二进制替换；正式执行仍会检查/恢复登录自启"
        exit 0
    }
    Write-Host "动作:    $Action"
    Write-Host "安装权限: $effectiveScope"
    Write-Host "程序目录: $InstallDir"
    Write-Host "安装源:  $($resolved.SourceText)"
    Write-Host "版本:    $($resolved.Version.Text)"
    Write-Host "文件:    $($resolved.Path)"
    Write-Host "校验:    $($resolved.Verify)"
    if (Test-VersionGt $resolved.Version $installedVer) {
        Write-Host "决策:      候选版本更高，可继续"
    } else {
        Write-Host "决策:      当前版本不低于候选版本，跳过二进制替换，但仍会检查/恢复登录自启"
    }
    if ($resolved.Temp) { Remove-Item -LiteralPath $resolved.Temp -Force -ErrorAction SilentlyContinue }
    Write-Host "dry-run: 仅解析安装源，未安装、未注册任务、未改防火墙"
    exit 0
}

if ($Action -eq "uninstall") {
    # DEV-393：先禁自启 + 停任务 + 兜底结束残留进程，确认后再删任务定义。
    $remaining = Stop-MhminerTaskAndProcesses
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        # -Confirm:$false 跳过交互确认；任务定义删除后没有自动恢复旧任务的步骤。
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "后台已停止、登录自启已取消，计划任务 $TaskName 已移除"
    } else {
        Write-Host "计划任务 $TaskName 不存在，跳过（残留进程已按程序路径清理）"
    }
    # 普通用户版不触碰防火墙；管理员版建立的规则需要管理员版自己清理。
    RemoveFirewall
    # 故意**不删**程序目录与数据库：卸载程序不等于销毁配置与凭据。
    Write-Host "已保留 $InstallDir（含数据文件 $db，如需删除请手动处理）"
    if ($remaining -gt 0) {
        Write-Host "警告: 仍有 $remaining 个 $exe 进程未退出，请手工确认" -ForegroundColor Yellow
        exit 1
    }
    exit 0
}

# DEV-366：update 只换二进制，必须命中同一 InstallDir 的已有任务，避免更新到新目录却仍启动旧路径。
if ($Action -eq "update" -and -not $task) {
    Fail "未找到已有计划任务 $TaskName，请先执行 -Action install"
}
if ($Action -eq "update" -and $task.Actions.Count -gt 0) {
    $existingExe = $task.Actions[0].Execute
    if ($existingExe -and $existingExe -ne $exe) {
        Fail "现有任务指向 $existingExe，与 -InstallDir $InstallDir 不一致；请用相同 -InstallDir，或改用 -Action install"
    }
}

# DEV-365：解析最终来源；远程下载包落在临时文件，复制后回收。
Assert-NotAlreadyInstalled
$installedVer = Get-InstalledVersion $exe
$resolved = Resolve-Source $SourceMode $baseUrl $Source $installedVer
if (-not $resolved) {
    # DEV-394：Resolve-Source 返回 null 只发生在“版本不更高、零下载”分支；仍要恢复登录自启。
    Ensure-MhminerTask
    Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    exit 0
}
Write-Host "动作:    $Action"
Write-Host "安装源:  $($resolved.SourceText)"
Write-Host "版本:    $($resolved.Version.Text)"
Write-Host "校验:    $($resolved.Verify)"
# DEV-378：三方预检已在 Resolve-Source 中完成；此处保留兜底，正常路径不会触发。
if (-not (Test-VersionGt $resolved.Version $installedVer)) {
    Write-Host "当前版本不低于候选版本（$($installedVer.Text) >= $($resolved.Version.Text)），跳过二进制替换" -ForegroundColor Yellow
    # DEV-394：卸载只删任务、保留二进制；版本相同也要把登录自启补回来。
    Ensure-MhminerTask
    Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($resolved.Temp) { Remove-Item -LiteralPath $resolved.Temp -Force -ErrorAction SilentlyContinue }
    exit 0
}

# 1) 目录：普通用户创建程序目录（默认 C:\mhminer，Authenticated Users 通常可建子目录）。
# 数据文件由程序首启自建，本脚本不预建、不迁移、不提示；无写权限时给可操作的授权指引。
try {
    New-Item -ItemType Directory -Force -Path $InstallDir -ErrorAction Stop | Out-Null
} catch {
    Fail "普通用户无法创建程序目录 $InstallDir；请让管理员先建目录并授权（icacls `"$InstallDir`" /grant `"$currentUser`":(OI)(CI)M），或用 -InstallDir 指向可写目录"
}

# 2) 停旧实例再覆盖（运行中的 exe 不能覆盖，但安装期不是自更新，直接停更稳）。
# 只停止由本脚本命名任务启动的实例；停止错误被忽略，固定等待 800ms 也不是进程退出完成通知。
if ($task) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 800
}
# -Force 覆盖旧 exe，但没有 .bak/回滚副本；若源与目标是同一文件或文件仍被占用，会在这里失败。
try {
    Copy-Item -Force $resolved.Path $exe -ErrorAction Stop
} catch {
    Fail "普通用户无法写入 $exe；请让管理员授权当前用户修改 $InstallDir（icacls `"$InstallDir`" /grant `"$currentUser`":(OI)(CI)M），或用 -InstallDir 指向可写目录"
}
if ($resolved.Temp) { Remove-Item -LiteralPath $resolved.Temp -Force -ErrorAction SilentlyContinue }
Write-Host "已$(if ($Action -eq 'update') {'更新'} else {'安装'}): $exe"

# 3) 任务定义在 install/update 都自检；版本不更高而跳过二进制也要恢复登录自启。本脚本不改防火墙。
Ensure-MhminerTask

# 注册/确认后立即启动，不必等待下次开机；固定等待两秒只用于粗略观察，不检测任务状态或端口就绪。
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 2

# 4) 告诉用户从哪进后台（不打印口令：`-show-credentials` 才是唯一出口）。
# 所有命令都只是输出给操作者，脚本不会自动读取账号、探测 Web 端口或验证任务确实保持运行。
Write-Host ""
Write-Host "完成。后台地址: http://127.0.0.1:<web_port>/  （默认 8888，以设置页为准）"
Write-Host "查看账号口令: & `"$exe`" -show-credentials"
Write-Host "查看运行状态: Get-ScheduledTask -TaskName $TaskName | Get-ScheduledTaskInfo"
Write-Host "卸载:         powershell -File scripts\install-windows-user.ps1 -Action uninstall"
Write-Host "注意:         当前用户登录时启动；注销后不运行。要开机自启请用管理员版 install-windows.ps1"
if ($Mode -eq "client") {
    Write-Host "形态:         矿场端（-c）—— 管理面币种仅 _mhs_，抽水入口已锁"
}
