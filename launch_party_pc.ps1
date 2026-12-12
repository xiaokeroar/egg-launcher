#requires -Version 5.1
<#
.SYNOPSIS
    蛋仔派对（party_pc）PC 客户端启动器。

.DESCRIPTION
    通过临时计划任务把 bin\client.exe 脱离终端启动，等游戏窗口出现后再删除任务。
    需要的话可以先 kill 旧进程、清理残留单实例锁。
    支持 start / stop / status / restart 四个动作。

    为什么这么复杂：从 DSH 或终端里直接 Start-Process，子进程会随父进程退出被回收；
    而把 client.exe 直接当计划任务 Action 时，游戏会卡在初始化、永远不出窗口。
    所以用「计划任务 + cmd.exe 包装 + 工作目录」的方式启动，详见项目 README。

.PARAMETER Action
    start（默认）/ stop / status / restart。

.PARAMETER GameRoot
    游戏根目录。默认依次尝试 D:\FeverApps\party_pc、F:\party_pc、F:\FeverApps\party_pc。

.PARAMETER Exe
    client.exe 完整路径，默认 <GameRoot>\bin\client.exe。

.PARAMETER ClientArgs
    传给 client.exe 的额外参数（字符串原样拼接）。

.PARAMETER Foreground
    前台直接启动（调试用；终端关掉游戏就没了）。

.PARAMETER Wait
    启动成功后阻塞到游戏退出。

.PARAMETER WaitSeconds
    等待游戏窗口出现的秒数，默认 60。

.PARAMETER AllowMultiple
    已在运行时仍然再启动一个（默认检测到已运行会直接返回）。

.PARAMETER LogPath
    脚本日志路径，默认 <GameRoot>\logs\launcher.log。

.PARAMETER TaskName
    临时计划任务名，默认 PartyPcClient-Launcher。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\launch_party_pc.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\launch_party_pc.ps1 -Action status

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\launch_party_pc.ps1 -Action restart
#>
[CmdletBinding()]
param(
    [ValidateSet('start', 'stop', 'status', 'restart')]
    [string]$Action = 'start',

    [string]$GameRoot = '',

    [string]$Exe = '',

    [string]$ClientArgs = '',

    [switch]$Foreground,

    [switch]$Wait,

    [ValidateRange(5, 600)]
    [int]$WaitSeconds = 60,

    [switch]$AllowMultiple,

    [string]$LogPath = '',

    [string]$TaskName = 'PartyPcClient-Launcher'
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$script:Version = '2.1.0'
$script:LogFile = ''
$script:LogEncoding = New-Object System.Text.UTF8Encoding($true)
$script:WindowRegex = '蛋仔派对|Eggy\s*Party|party_pc'
$script:GameRoot = ''
$script:ExePath = ''
$script:LogPath = ''
$script:LockRoot = ''
$script:Taskkill = ''
$script:Schtasks = ''
$script:Foreground = [bool]$Foreground

function Write-Log {
    param(
        [Parameter(Position = 0)][string]$Message = '',
        [Parameter(Position = 1)][string]$Level = 'INFO'
    )
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = '[{0}] [{1}] {2}' -f $stamp, $Level, $Message
    $color = 'Gray'
    switch ($Level) {
        'OK' { $color = 'Green' }
        'WARN' { $color = 'Yellow' }
        'ERROR' { $color = 'Red' }
    }
    Write-Host $line -ForegroundColor $color
    if ($script:LogFile) {
        try {
            [System.IO.File]::AppendAllText($script:LogFile, $line + "`r`n", $script:LogEncoding)
        } catch {
            $script:LogFile = ''
        }
    }
}

function Initialize-Log {
    param([string]$Path)
    $script:LogFile = ''
    if (-not $Path) { return }
    try {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        [System.IO.File]::AppendAllText($Path, '', $script:LogEncoding)
        $script:LogFile = $Path
    } catch {
        Write-Host ('[WARN] 无法写入日志文件 {0}：{1}' -f $Path, $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Initialize-Context {
    $script:GameRoot = $GameRoot
    if (-not $script:GameRoot) {
        foreach ($cand in @('D:\FeverApps\party_pc', 'F:\party_pc', 'F:\FeverApps\party_pc')) {
            if (Test-Path -LiteralPath (Join-Path $cand 'bin\client.exe')) {
                $script:GameRoot = $cand
                break
            }
        }
    }
    if (-not $script:GameRoot) {
        throw '找不到游戏目录：请用 -GameRoot 指定，例如 -GameRoot "F:\party_pc"。'
    }
    if (-not (Test-Path -LiteralPath $script:GameRoot)) {
        throw ('游戏目录不存在：' + $script:GameRoot)
    }
    if ($Exe) {
        $script:ExePath = $Exe
    } else {
        $script:ExePath = Join-Path $script:GameRoot 'bin\client.exe'
    }
    if (-not (Test-Path -LiteralPath $script:ExePath)) {
        throw ('客户端不存在：' + $script:ExePath)
    }
    $script:ExePath = (Resolve-Path -LiteralPath $script:ExePath).Path
    if ($LogPath) {
        $script:LogPath = $LogPath
    } else {
        $script:LogPath = Join-Path $script:GameRoot 'logs\launcher.log'
    }
    $script:LockRoot = Join-Path $script:GameRoot 'Documents\pc_lock'
    $script:Taskkill = Join-Path $env:WINDIR 'System32\taskkill.exe'
    $script:Schtasks = Join-Path $env:WINDIR 'System32\schtasks.exe'
}

function Invoke-Native {
    param(
        [string]$FilePath,
        [string[]]$Arguments = @()
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = @()
    $code = -1
    try {
        $output = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
    } catch {
        $output = @($_.Exception.Message)
        $code = -1
    } finally {
        $ErrorActionPreference = $prev
    }
    $text = (@($output) | ForEach-Object { $_.ToString() }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Output = $text.Trim() }
}

function Test-PidAlive {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return $false }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    return [bool]$p
}

# ---------------------------------------------------------------------------
# 窗口枚举（user32）：判定「游戏窗口是否出现」，比 Process.MainWindowHandle 可靠
# ---------------------------------------------------------------------------
function Initialize-WindowApi {
    if (-not ('PartyPcWin32' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PartyPcWin32
{
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern int GetWindowTextLengthW(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    public static string[] List()
    {
        List<string> rows = new List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            int len = GetWindowTextLengthW(h);
            if (len <= 0)
            {
                return true;
            }
            StringBuilder sb = new StringBuilder(len + 2);
            GetWindowTextW(h, sb, sb.Capacity);
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            string visible = IsWindowVisible(h) ? "1" : "0";
            rows.Add(h.ToInt64().ToString() + "\t" + pid.ToString() + "\t" + visible + "\t" + sb.ToString());
            return true;
        }, IntPtr.Zero);
        return rows.ToArray();
    }
}
'@
    }
}

function Get-PartyWindows {
    Initialize-WindowApi
    $result = @()
    foreach ($row in @([PartyPcWin32]::List())) {
        $parts = $row.Split("`t", 4)
        if ($parts.Count -lt 4) { continue }
        $title = $parts[3]
        if ($title -notmatch $script:WindowRegex) { continue }
        $result += [pscustomobject]@{
            Handle  = [int64]$parts[0]
            Pid     = [int]$parts[1]
            Visible = ($parts[2] -eq '1')
            Title   = $title
        }
    }
    return $result
}

function Get-ClientInfo {
    $result = @()
    foreach ($proc in @(Get-Process -Name client -ErrorAction SilentlyContinue)) {
        $path = ''
        try { $path = $proc.Path } catch { $path = '' }
        if ($path -and $path -ne $script:ExePath) { continue }
        $result += [pscustomobject]@{
            Pid             = $proc.Id
            WorkingSetMB    = [math]::Round($proc.WorkingSet64 / 1MB, 1)
            Threads         = $proc.Threads.Count
            MainWindowHandle = $proc.MainWindowHandle.ToInt64()
            MainWindowTitle = $proc.MainWindowTitle
        }
    }
    return $result
}

function Get-PartyWindow {
    $pids = @()
    foreach ($proc in @(Get-ClientInfo)) { $pids += $proc.Pid }
    if ($pids.Count -eq 0) { return $null }
    foreach ($win in @(Get-PartyWindows)) {
        if ($pids -contains $win.Pid) { return $win }
    }
    return $null
}

function Read-TextShared {
    param([string]$Path)
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8, $true)
        try {
            return $reader.ReadToEnd()
        } finally {
            $reader.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

function Get-GameLogSnapshot {
    $path = Join-Path $script:GameRoot 'log.txt'
    $snap = [pscustomobject]@{
        Path      = $path
        Exists    = $false
        Length    = 0
        LastWrite = $null
        Tail      = @()
    }
    if (Test-Path -LiteralPath $path) {
        $snap.Exists = $true
        try {
            $fi = Get-Item -LiteralPath $path
            $snap.Length = $fi.Length
            $snap.LastWrite = $fi.LastWriteTime
        } catch { }
        try {
            $logText = Read-TextShared -Path $path
            $lines = @($logText -split "`r?`n" | Where-Object { $_ -ne '' })
            if ($lines.Count -gt 0) {
                $take = [math]::Min(2, $lines.Count)
                $snap.Tail = @($lines[($lines.Count - $take)..($lines.Count - 1)])
            }
        } catch {
            $snap.Tail = @()
        }
    }
    return $snap
}

function Remove-StaleLocks {
    if (-not (Test-Path -LiteralPath $script:LockRoot)) { return }
    foreach ($dir in @(Get-ChildItem -LiteralPath $script:LockRoot -Directory -ErrorAction SilentlyContinue)) {
        $procId = 0
        if ([int]::TryParse($dir.Name, [ref]$procId)) {
            if (Test-PidAlive $procId) { continue }
        }
        try {
            Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop
            Write-Log ('清理残留单实例锁目录：' + $dir.FullName) 'INFO'
        } catch {
            Write-Log ('清理残留单实例锁失败：{0}（{1}）' -f $dir.FullName, $_.Exception.Message) 'WARN'
        }
    }
}

function Show-ClientDetails {
    $procs = @(Get-ClientInfo)
    foreach ($proc in $procs) {
        Write-Log ('进程：PID {0}，内存 {1} MB，线程 {2}，主窗口句柄 {3}，标题「{4}」' -f $proc.Pid, $proc.WorkingSetMB, $proc.Threads, $proc.MainWindowHandle, $proc.MainWindowTitle) 'INFO'
    }
    $win = Get-PartyWindow
    if ($win) {
        Write-Log ('窗口：PID {0}，可见={1}，标题「{2}」' -f $win.Pid, $win.Visible, $win.Title) 'INFO'
    }
    $snap = Get-GameLogSnapshot
    if ($snap.Exists) {
        Write-Log ('log.txt：{0} 字节，最后写入 {1:yyyy-MM-dd HH:mm:ss}' -f $snap.Length, $snap.LastWrite) 'INFO'
        foreach ($line in $snap.Tail) {
            Write-Log ('  log.txt | ' + $line) 'INFO'
        }
    } else {
        Write-Log '没有找到 log.txt。' 'WARN'
    }
}

# ---------------------------------------------------------------------------
# 计划任务：创建 -> 运行 -> 删除
# ---------------------------------------------------------------------------
function Test-LauncherTask {
    $r = Invoke-Native -FilePath $script:Schtasks -Arguments @('/Query', '/TN', $TaskName)
    return ($r.ExitCode -eq 0)
}

function Remove-LauncherTask {
    for ($i = 1; $i -le 3; $i++) {
        if (-not (Test-LauncherTask)) { return $true }
        $r = Invoke-Native -FilePath $script:Schtasks -Arguments @('/Delete', '/TN', $TaskName, '/F')
        if ($r.ExitCode -eq 0) {
            Write-Log ('已删除临时计划任务「{0}」。' -f $TaskName) 'INFO'
            return $true
        }
        Start-Sleep -Milliseconds 800
    }
    Write-Log ('删除临时计划任务「{0}」失败：{1}' -f $TaskName, $r.Output) 'WARN'
    return $false
}

function New-TaskXml {
    param(
        [string]$Command,
        [string]$Arguments,
        [string]$WorkingDirectory
    )
    $esc = [System.Security.SecurityElement]::Escape
    $xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>临时任务：脱离终端启动party_pc客户端（由 launch_party_pc.ps1 创建，随后自动删除）</Description>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <StartBoundary>2099-01-01T00:00:00</StartBoundary>
      <Enabled>false</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>false</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$(($esc.Invoke($Command)))</Command>
      <Arguments>$(($esc.Invoke($Arguments)))</Arguments>
      <WorkingDirectory>$(($esc.Invoke($WorkingDirectory)))</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@
    $dirs = @($env:TEMP, $PSScriptRoot) | Where-Object { $_ }
    $path = $null
    foreach ($dir in $dirs) {
        try {
            $candidate = Join-Path $dir ('PartyPcClientTask_' + $PID + '.xml')
            [System.IO.File]::WriteAllText($candidate, $xml, [System.Text.Encoding]::Unicode)
            $path = $candidate
            break
        } catch {
            $path = $null
        }
    }
    if (-not $path) { throw '无法创建计划任务 XML 文件（%TEMP% 与脚本目录都不可写）。' }
    return $path
}

function Start-ViaScheduledTask {
    $argString = '/c cd /d "{0}" && "{1}"' -f $script:GameRoot, $script:ExePath
    if ($ClientArgs) {
        $argString += (' ' + $ClientArgs)
    }
    $xmlPath = $null
    try {
        $xmlPath = New-TaskXml -Command 'cmd.exe' -Arguments $argString -WorkingDirectory $script:GameRoot
    } catch {
        Write-Log $_.Exception.Message 'WARN'
        return $false
    }
    $create = Invoke-Native -FilePath $script:Schtasks -Arguments @('/Create', '/TN', $TaskName, '/XML', $xmlPath, '/F')
    Remove-Item -LiteralPath $xmlPath -Force -ErrorAction SilentlyContinue
    if ($create.ExitCode -ne 0) {
        Write-Log ('创建临时计划任务失败：' + $create.Output) 'WARN'
        return $false
    }
    $run = Invoke-Native -FilePath $script:Schtasks -Arguments @('/Run', '/TN', $TaskName)
    if ($run.ExitCode -ne 0) {
        Write-Log ('运行临时计划任务失败：' + $run.Output) 'WARN'
        Remove-LauncherTask | Out-Null
        return $false
    }
    Write-Log ('已通过计划任务「{0}」触发客户端（任务稍后自动删除）。' -f $TaskName) 'OK'
    return $true
}

function Start-ViaShortcut {
    try {
        $lnk = Join-Path $PSScriptRoot 'party_pc.lnk'
        $shell = New-Object -ComObject WScript.Shell
        $sc = $shell.CreateShortcut($lnk)
        $sc.TargetPath = $script:ExePath
        $sc.WorkingDirectory = $script:GameRoot
        $sc.WindowStyle = 1
        $sc.Description = '蛋仔派对'
        $sc.Save()
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $lnk + '"')
        Start-Sleep -Milliseconds 1200
        Remove-Item -LiteralPath $lnk -Force -ErrorAction SilentlyContinue
        Write-Log '计划任务不可用，已改用快捷方式启动。' 'WARN'
        return $true
    } catch {
        Write-Log ('快捷方式启动失败：' + $_.Exception.Message) 'WARN'
        return $false
    }
}

function Start-DetachedClient {
    if (Start-ViaScheduledTask) { return $true }
    if (Start-ViaShortcut) { return $true }
    Write-Log '兜底：直接 Start-Process 启动（关闭本终端可能带走游戏）。' 'WARN'
    try {
        $proc = Start-Process -FilePath $script:ExePath -WorkingDirectory $script:GameRoot -ArgumentList $ClientArgs -PassThru
        Write-Log ('已直接启动，PID {0}' -f $proc.Id) 'OK'
        return $true
    } catch {
        Write-Log ('直接启动失败：' + $_.Exception.Message) 'ERROR'
        return $false
    }
}

function Wait-ForClientReady {
    param([int]$TimeoutSeconds = 60)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $snap = Get-GameLogSnapshot
    $baseline = $snap.Length
    $lastLogAt = 0.0
    Initialize-WindowApi
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $win = Get-PartyWindow
        if ($win) {
            return [pscustomobject]@{
                Ready   = $true
                Reason  = 'window'
                Window  = $win
                Elapsed = [int]$sw.Elapsed.TotalSeconds
            }
        }
        $snap = Get-GameLogSnapshot
        if ($snap.Exists -and $snap.Length -gt $baseline) {
            if (($sw.Elapsed.TotalSeconds - $lastLogAt) -ge 5) {
                Write-Log ('log.txt 正在增长（{0} 字节），客户端正在初始化…' -f $snap.Length) 'INFO'
                $lastLogAt = $sw.Elapsed.TotalSeconds
            }
            $baseline = $snap.Length
        }
        if (-not $script:Foreground -and $sw.Elapsed.TotalSeconds -ge 25 -and @(Get-ClientInfo).Count -eq 0) {
            return [pscustomobject]@{ Ready = $false; Reason = 'process-exited'; Window = $null; Elapsed = [int]$sw.Elapsed.TotalSeconds }
        }
        Start-Sleep -Milliseconds 1000
    }
    return [pscustomobject]@{ Ready = $false; Reason = 'timeout'; Window = $null; Elapsed = [int]$sw.Elapsed.TotalSeconds }
}

function Wait-ForClientExit {
    while (@(Get-ClientInfo).Count -gt 0) {
        Start-Sleep -Seconds 1
    }
    Write-Log '客户端进程已全部退出。' 'OK'
}

# ---------------------------------------------------------------------------
# 动作
# ---------------------------------------------------------------------------
function Start-ClientFlow {
    $existing = @(Get-ClientInfo)
    if ($existing.Count -gt 0) {
        $pids = @($existing | ForEach-Object { $_.Pid }) -join ', '
        if ($AllowMultiple) {
            Write-Log ('客户端已在运行（PID {0}），-AllowMultiple 已指定，继续尝试启动。' -f $pids) 'WARN'
        } elseif (-not $script:Foreground) {
            Write-Log ('客户端已在运行：PID {0}。如需重启请用 -Action restart。' -f $pids) 'OK'
            return 0
        }
    }

    Remove-StaleLocks

    if ($script:Foreground) {
        Write-Log ('前台启动客户端：' + $script:ExePath)
        Write-Log ('工作目录：' + $script:GameRoot)
        try {
            $proc = Start-Process -FilePath $script:ExePath -WorkingDirectory $script:GameRoot -ArgumentList $ClientArgs -PassThru
            Write-Log ('已前台启动，PID {0}' -f $proc.Id) 'OK'
        } catch {
            Write-Log ('前台启动失败：' + $_.Exception.Message) 'ERROR'
            return 2
        }
    } else {
        Write-Log ('启动客户端：' + $script:ExePath)
        Write-Log ('工作目录：' + $script:GameRoot)
        if (-not (Start-DetachedClient)) {
            return 2
        }
    }

    $result = Wait-ForClientReady -TimeoutSeconds $WaitSeconds
    if ($result.Ready) {
        Write-Log ('客户端已启动：PID {0}，窗口「{1}」，耗时 {2} 秒。' -f $result.Window.Pid, $result.Window.Title, $result.Elapsed) 'OK'
        Remove-LauncherTask | Out-Null
        Show-ClientDetails
        if ($Wait) { Wait-ForClientExit }
        return 0
    }

    Remove-LauncherTask | Out-Null
    if ($result.Reason -eq 'process-exited') {
        Write-Log ('启动失败：{0} 秒内没有发现客户端进程，可能被安全软件拦截或参数错误。' -f $result.Elapsed) 'ERROR'
        return 2
    }
    if (@(Get-ClientInfo).Count -gt 0) {
        Write-Log ('{0} 秒内还没看到游戏窗口，但客户端进程仍在运行（可能仍在初始化）。' -f $WaitSeconds) 'WARN'
        Show-ClientDetails
        return 0
    }
    Write-Log ('{0} 秒内没有发现游戏窗口，也没有客户端进程。' -f $WaitSeconds) 'ERROR'
    return 2
}

function Stop-ClientFlow {
    $procs = @(Get-ClientInfo)
    if ($procs.Count -eq 0) {
        Write-Log '没有发现正在运行的客户端进程。' 'OK'
    } else {
        $exitCode = 0
        for ($round = 1; $round -le 3; $round++) {
            $procs = @(Get-ClientInfo)
            if ($procs.Count -eq 0) { break }
            foreach ($proc in $procs) {
                Write-Log ('结束客户端进程 PID {0}…' -f $proc.Pid) 'INFO'
                $r = Invoke-Native -FilePath $script:Taskkill -Arguments @('/PID', [string]$proc.Pid, '/T', '/F')
                if ($r.ExitCode -ne 0) {
                    Write-Log ('结束 PID {0} 失败：{1}' -f $proc.Pid, $r.Output) 'WARN'
                }
            }
            # 游戏退出有延迟：taskkill 返回成功后进程还会存活几秒，轮询确认
            for ($i = 0; $i -lt 10; $i++) {
                Start-Sleep -Seconds 1
                if (@(Get-ClientInfo).Count -eq 0) { break }
            }
            if (@(Get-ClientInfo).Count -eq 0) { break }
        }
        $left = @(Get-ClientInfo)
        if ($left.Count -eq 0) {
            Write-Log '客户端已退出。' 'OK'
        } else {
            foreach ($proc in $left) {
                Write-Log ('进程仍在运行：PID {0}' -f $proc.Pid) 'ERROR'
            }
            $exitCode = 1
        }
        Remove-LauncherTask | Out-Null
        Remove-StaleLocks
        return $exitCode
    }

    Remove-LauncherTask | Out-Null
    Remove-StaleLocks
    return 0
}

function Show-Status {
    $procs = @(Get-ClientInfo)
    if ($procs.Count -eq 0) {
        Write-Log '客户端：未运行' 'INFO'
    } else {
        Show-ClientDetails
    }
    if (Test-LauncherTask) {
        Write-Log ('计划任务：存在「{0}」（正常启动流程结束后会被删除）' -f $TaskName) 'WARN'
    } else {
        Write-Log '计划任务：无残留' 'INFO'
    }
    return 0
}

# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------
$exitCode = 0
try {
    Initialize-Context
    Initialize-Log -Path $script:LogPath
    Write-Log ('===== party_pc 客户端启动器 v{0} | Action={1} =====' -f $script:Version, $Action) 'INFO'
    Write-Log ('游戏目录：' + $script:GameRoot) 'INFO'
    Write-Log ('客户端：' + $script:ExePath) 'INFO'

    switch ($Action) {
        'start' {
            $exitCode = Start-ClientFlow
        }
        'stop' {
            $exitCode = Stop-ClientFlow
        }
        'status' {
            $exitCode = Show-Status
        }
        'restart' {
            $exitCode = Stop-ClientFlow
            if ($exitCode -eq 0) {
                Start-Sleep -Seconds 2
                $exitCode = Start-ClientFlow
            }
        }
    }
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Host ('[ERROR] ' + $_.Exception.Message) -ForegroundColor Red
    $exitCode = 1
}
Write-Log ('脚本结束，退出码：' + $exitCode) 'INFO'
exit $exitCode
