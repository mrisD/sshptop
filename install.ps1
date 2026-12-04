<#
.SYNOPSIS
  natapp SSH 隧道：一键部署到目标机 + 配置本机 ssh 别名（Windows 端安装脚本）。

.DESCRIPTION
  两种用法：

  A. 远程部署（推荐）—— 通过已能 ssh 的目标机，把 install.sh 推上去跑：
       .\install.ps1 -Target 192.168.1.50 -SshUser user -Token <TCP隧道token> `
                     -IdentityFile C:\Users\you\.ssh\id_ed25519_board
     它会在目标机安装/更新客户端、配好开机自启、拿到公网地址，
     然后写本机 ~/.ssh/config 的 Host 别名，最后验证一次登录。

  B. 只配置本机（目标机已经装好了）：
       .\install.ps1 -Addr your-free.natappfree.cc:33436 -User user `
                     -IdentityFile C:\Users\you\.ssh\id_ed25519_board

  卸载（目标机）：.\install.ps1 -Target <ip> -SshUser <user> -Uninstall

.PARAMETER Token
  TCP 隧道的 authtoken（16 位字母数字）。必须来自 natapp 控制台「协议 = TCP」那条隧道。

.PARAMETER Target
  目标机的 IP / 域名（从本机能 ssh 过去）。目标机需已装 sshd 且你能免密登录。

.PARAMETER SshUser
  目标机的登录用户名，同时会写进本机的 Host 别名。

.PARAMETER IdentityFile
  登录目标机用的私钥；也会写进 Host 别名，保证以后 `ssh <Alias>` 能直接进。

.PARAMETER RemotePort
  目标机 sshd 端口（默认 22）。

.PARAMETER Addr
  只配本机时用：隧道当前的公网地址 host:port。

.PARAMETER User
  只配本机时用：目标机用户名。

.PARAMETER Alias
  本机 ssh 别名，默认 nj（写成 ~/.ssh/config 里的 Host 段）。

.PARAMETER Harden
  顺便关闭目标机的密码登录（需要目标机 sudo 免密；否则 install.sh 会打印手动命令）。

.PARAMETER NoConnect
  只部署/配置，不验证也不登录。

.PARAMETER NoLogin
  部署 + 验证登录，但不进入交互式 shell（脚本化场景用）。

.PARAMETER Uninstall
  在目标机上停隧道并移除开机自启（保留 ~/natapp 文件）。

.EXAMPLE
  .\install.ps1 -Target 192.168.1.50 -SshUser user -Token <TCP隧道token> -IdentityFile C:\Users\you\.ssh\id_ed25519_board
.EXAMPLE
  .\install.ps1 -Addr your-free.natappfree.cc:33436 -User user -NoConnect
.EXAMPLE
  .\install.ps1 -Target 192.168.1.50 -SshUser user -Uninstall
#>
[CmdletBinding()]
param(
    [string]$Token,
    [string]$Target,
    [string]$SshUser,
    [string]$IdentityFile,
    [int]$RemotePort = 22,
    [string]$Addr,
    [string]$User,
    [string]$Alias = 'nj',
    [string]$StopOld,
    [int]$StopOldPort = 22,
    [string]$StopOldKey,
    [switch]$Harden,
    [switch]$NoConnect,
    [switch]$NoLogin,
    [switch]$ResetHostKey,
    [switch]$Uninstall,
    [int]$TimeoutSec = 180
)

$ErrorActionPreference = 'Stop'
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$njScript = Join-Path $scriptDir 'ssh-nj.ps1'
$installSh = Join-Path $scriptDir 'install.sh'

function Info($m) { Write-Host "[i]  $m" -ForegroundColor Cyan }
function Ok($m) { Write-Host "[ok] $m" -ForegroundColor Green }
function Warn($m) { Write-Host "[!]  $m" -ForegroundColor Yellow }
function Fail($m) { Write-Host "[x]  $m" -ForegroundColor Red }

# ---------------------------------------------------------------- ssh 调用 ----
# Windows 自带的旧版 OpenSSH 在"非交互/无控制台"环境里，远端命令跑完后客户端
# 有时不会退出；这里用「完成标记 + 轮询」的方式保证不会卡死。
function Invoke-Ssh {
    param(
        [Parameter(Mandatory = $true)][string]$HostSpec,   # user@host 或 ~/.ssh/config 里的别名
        [Parameter(Mandatory = $true)][string]$Command,
        [string]$IdentityFile,
        [int]$Port = 22,
        [int]$TimeoutSec = 180
    )
    $argv = @('-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=accept-new')
    if ($IdentityFile) { $argv += @('-i', $IdentityFile) }
    if ($Port -ne 22) { $argv += @('-p', "$Port") }
    $argv += @($HostSpec, $Command)

    # 用后台 job 跑 ssh：Windows 自带的老版 ssh 在有控制台的前台场景里
    # 远端命令跑完后可能不退出（stdout 也会卡在缓冲区里），放进 job 里就正常。
    $job = Start-Job -ScriptBlock {
        param($a)
        try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
        & ssh @a 2>&1 | ForEach-Object { "$_" }
    } -ArgumentList (,$argv)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $text = ''
    while ((Get-Date) -lt $deadline) {
        if ($job.State -ne 'Running') { break }
        $text = (Receive-Job -Job $job -Keep -ErrorAction SilentlyContinue 2>&1 | Out-String)
        if ($text -match '(?m)^__DSH_(OK|FAIL)__') { Start-Sleep -Milliseconds 400; break }
        Start-Sleep -Milliseconds 400
    }
    $text = (Receive-Job -Job $job -Keep -ErrorAction SilentlyContinue 2>&1 | Out-String)
    $done = ($job.State -eq 'Completed' -or $text -match '(?m)^__DSH_(OK|FAIL)__')
    Stop-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue

    return [pscustomobject]@{
        Ok        = ($text -match '(?m)^__DSH_OK__')
        Failed    = ($text -match '(?m)^__DSH_FAIL__')
        Completed = $done
        StdOut    = $text
        StdErr    = ''
    }
}

function Show-RemoteLog {
    param($Result)
    if ($Result.StdOut) { ($Result.StdOut -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^__DSH_' }) | ForEach-Object { Write-Host "  $_" } }
    if ($Result.StdErr) { ($Result.StdErr -split "`r?`n" | Where-Object { $_ -and $_ -notmatch 'warning:|Warning:|GetConsoleMode|Permanently added' }) | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray } }
}

# ---------------------------------------------------------------- 接管旧客户端 ----
if ($StopOld) {
    Info "接管：先在 $StopOld 上停掉客户端（一个 token 同时只能一台机器用）…"
    if ($Token) {
        # 只匹配 cmdline 里带这个 authtoken 的 natapp 进程，不动同一台机器上的其它隧道
        $tpl = @'
for p in $(pgrep -x natapp); do grep -qa -- -authtoken=__TOKEN__ /proc/$p/cmdline && kill $p; done; sleep 1; for p in $(pgrep -x natapp); do grep -qa -- -authtoken=__TOKEN__ /proc/$p/cmdline && kill -9 $p; done; crontab -l 2>/dev/null | grep -vF run-tunnel.sh | crontab - 2>/dev/null; sleep 1; if for p in $(pgrep -x natapp); do grep -qa -- -authtoken=__TOKEN__ /proc/$p/cmdline && echo X; done | grep -q X; then echo STILL_RUNNING; echo __DSH_FAIL__; else echo CLEAN; echo __DSH_OK__; fi
'@
        $stopCmd = $tpl.Trim().Replace('__TOKEN__', $Token)
        $what = '同 token 的 natapp'
    }
    else {
        $stopCmd = 'pkill -x natapp; sleep 1; pkill -9 -x natapp; crontab -l 2>/dev/null | grep -vF run-tunnel.sh | crontab - 2>/dev/null; sleep 1; if pgrep -x natapp >/dev/null; then echo STILL_RUNNING; echo __DSH_FAIL__; else echo CLEAN; echo __DSH_OK__; fi'
        $what = '该机器上所有 natapp（没给 -Token，粗粒度清理）'
    }
    $r = Invoke-Ssh -HostSpec $StopOld -Command $stopCmd -IdentityFile $StopOldKey -Port $StopOldPort -TimeoutSec 90
    Show-RemoteLog $r
    if ($r.Ok) { Ok "已停掉 $what" }
    else { Warn "没能完全停掉（可能需要 sudo，或那台机器连不上）：$what" }
    if (-not $Target -and -not $Addr) { exit 0 }
}

# ---------------------------------------------------------------- 参数校验 ----
if (-not $Target -and -not $Addr) {
    Write-Host ''
    Write-Host '用法：' -ForegroundColor Cyan
    Write-Host '  远程部署:  .\install.ps1 -Target <ip> -SshUser <user> -Token <TCP隧道token> [-IdentityFile <私钥>]'
    Write-Host '  只配本机:  .\install.ps1 -Addr <域名:端口> -User <user> [-IdentityFile <私钥>]'
    Write-Host '  卸载:      .\install.ps1 -Target <ip> -SshUser <user> -Uninstall'
    Write-Host ''
    Write-Host '也可直接双击 install.cmd 看提示。' -ForegroundColor DarkGray
    exit 2
}
if (-not (Test-Path $njScript)) { Fail "缺少 $njScript（本机配置靠它写 ~/.ssh/config）"; exit 2 }

$forwarding = $null
$remoteUser = $User

# ================================================================ A. 部署 ====
if ($Target) {
    if (-not $SshUser) { Fail '远程模式需要 -SshUser（目标机登录用户名）'; exit 2 }
    if (-not $Uninstall -and -not $Token) { Fail '远程模式需要 -Token（TCP 隧道 authtoken）'; exit 2 }
    if (-not (Test-Path $installSh)) { Fail "缺少 $installSh"; exit 2 }

    $spec = "$SshUser@$Target"
    $bytes = [System.IO.File]::ReadAllBytes($installSh)
    $b64 = [Convert]::ToBase64String($bytes)
    Info ("上传安装脚本到 {0}（{1:N0} 字节，base64 {2:N0} 字节）" -f $spec, $bytes.Length, $b64.Length)

    $remoteArgs = @('--json')
    if ($Token) { $remoteArgs += @('--token', $Token) }
    if ($RemotePort -ne 22) { $remoteArgs += @('--ssh-port', "$RemotePort") }
    if ($Harden) { $remoteArgs += '--harden' }
    if ($Uninstall) { $remoteArgs = @('--uninstall') }
    $argLine = $remoteArgs -join ' '

    $cmd = "printf %s '$b64' | base64 -d > /tmp/natapp-ssh-install.sh && bash /tmp/natapp-ssh-install.sh $argLine && echo __DSH_OK__ || echo __DSH_FAIL__"
    $r = Invoke-Ssh -HostSpec $spec -Command $cmd -IdentityFile $IdentityFile -Port $RemotePort -TimeoutSec $TimeoutSec
    Show-RemoteLog $r

    if (-not $r.Ok) {
        Fail '目标机上的安装没成功（上面是它的输出）'
        exit 1
    }
    Ok '目标机安装完成'

    if ($Uninstall) { Info '隧道已停、开机自启已移除'; exit 0 }

    # 从 JSON 里取公网地址
    $jsonLine = ($r.StdOut -split "`r?`n" | Where-Object { $_ -match '^\{"status":"online"' } | Select-Object -Last 1)
    if (-not $jsonLine) { Fail '没解析到公网地址（install.sh --json 没输出 online JSON），手动看目标机：~/natapp/status.sh'; exit 1 }
    $obj = $jsonLine | ConvertFrom-Json
    $forwarding = $obj.forwarding
    if (-not $remoteUser) { $remoteUser = $SshUser }
    Ok ("隧道公网地址: {0}" -f $forwarding)

    # 写本机 ssh 别名
    Info "写入本机 ssh 别名 Host $Alias …"
    $njArgs = @{ Addr = $forwarding; User = $remoteUser; Alias = $Alias; NoConnect = $true }
    if ($IdentityFile) { $njArgs['IdentityFile'] = ($IdentityFile -replace '\\', '/') }
    if ($ResetHostKey) { $njArgs['ResetHostKey'] = $true }
    & $njScript @njArgs
}
# ======================================================= B. 只配本机 ====
elseif ($Addr) {
    if (-not $User) { Fail '需要 -User（目标机用户名）'; exit 2 }
    $njArgs = @{ Addr = $Addr; User = $User; Alias = $Alias; NoConnect = $true }
    if ($IdentityFile) { $njArgs['IdentityFile'] = ($IdentityFile -replace '\\', '/') }
    if ($ResetHostKey) { $njArgs['ResetHostKey'] = $true }
    & $njScript @njArgs
    $forwarding = $Addr
    $remoteUser = $User
}

if (-not $forwarding) { Fail '没拿到隧道地址，什么都没做成'; exit 1 }

# ================================================================ 验证 ====
if ($NoConnect) {
    Ok "完成。登录用: ssh $Alias"
    exit 0
}

Info "验证登录（ssh $Alias）…"
$probe = Invoke-Ssh -HostSpec $Alias -Command "hostname; whoami; echo __DSH_OK__" -TimeoutSec 30
if ($probe.Ok) {
    $who = ($probe.StdOut -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^__DSH' }) -join ' / '
    Ok "登录成功: $who"
}
else {
    Warn '验证没通过（隧道地址可能刚变，或目标机 sshd/密钥没配对）'
    Show-RemoteLog $probe
    Warn "先试: ssh $Alias ；地址变了就在目标机跑 ~/natapp/status.sh 再看一次"
    exit 1
}

if ($NoLogin) {
    Ok "完成。登录用: ssh $Alias"
    exit 0
}

Info "进入 ssh $Alias …"
& ssh $Alias
