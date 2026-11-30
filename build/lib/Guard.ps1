#Requires -Version 5.1
<#
  webview2-lite · 运行守卫
  安装/卸载前检查有没有程序正在使用这套 WebView2 运行时，并把"是哪个应用在用"解析出来。
  只处理路径落在 EdgeWebView\Application\ 下的 msedgewebview2.exe，不碰其它进程。
#>

function Get-Wv2ProcessOwnerChain {
    param([int]$ProcessId, [hashtable]$Cache, [int]$MaxDepth = 8)
    $cur = $ProcessId
    for ($i = 0; $i -lt $MaxDepth; $i++) {
        if (-not $Cache.ContainsKey($cur)) { break }
        $p = $Cache[$cur]
        if ($p.Name -ne 'msedgewebview2.exe') {
            $exePath = $null
            if ($p.PSObject.Properties['ExecutablePath']) { $exePath = $p.ExecutablePath }
            return [pscustomobject]@{ Name = $p.Name; Pid = [int]$p.ProcessId; Path = $exePath }
        }
        $cur = [int]$p.ParentProcessId
    }
    return [pscustomobject]@{ Name = $null; Pid = $null; Path = $null }
}

function Get-Wv2RunningProcesses {
    <#
      .SYNOPSIS
        列出正在使用 WebView2 运行时的进程，并解析宿主应用。
      .PARAMETER InstallRoot
        只认路径在此目录下的进程；缺省 = 整个 EdgeWebView\Application\。
    #>
    param([string]$InstallRoot)

    if (-not $InstallRoot) { $InstallRoot = (Get-Wv2ApplicationRoot) }
    $InstallRoot = $InstallRoot.TrimEnd('\')

    $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
    $cache = @{}
    foreach ($p in $all) { $cache[[int]$p.ProcessId] = $p }

    $rows = New-Object System.Collections.ArrayList
    foreach ($p in $all) {
        if ($p.Name -ne 'msedgewebview2.exe') { continue }
        $exe = $p.ExecutablePath
        if (-not $exe -and $p.CommandLine) {
            if ($p.CommandLine -match '^\s*"([^"]+\.exe)"') { $exe = $matches[1] }
            elseif ($p.CommandLine -match '^\s*(\S+\.exe)') { $exe = $matches[1] }
        }
        if (-not $exe) { continue }
        # 补尾部反斜杠：否则 ...\158.0.4370.4 会把 ...\158.0.4370.45 误判成同一版本
    if (-not $exe.StartsWith($InstallRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
        $owner = Get-Wv2ProcessOwnerChain -ProcessId ([int]$p.ProcessId) -Cache $cache
        [void]$rows.Add([pscustomobject]@{
            pid       = [int]$p.ProcessId
            path      = $exe
            host      = $owner.Name
            hostPid   = $owner.Pid
            hostPath  = $owner.Path
        })
    }
    return @($rows)
}

function Get-Wv2RunningSummary {
    param([string]$InstallRoot)
    # 注意：函数 return @() 会变成"无输出"，赋值得到 $null；$null.Count 在 StrictMode 2.0 下会抛异常
    $procs = @(Get-Wv2RunningProcesses -InstallRoot $InstallRoot)
    $groups = $procs | Group-Object { if ($_.host) { $_.host } else { '(未知宿主)' } } |
              Sort-Object Count -Descending
    $items = foreach ($g in $groups) {
        [pscustomobject]@{
            host  = $g.Name
            count = $g.Count
            pids  = @($g.Group | ForEach-Object { $_.pid })
            hosts = @($g.Group | ForEach-Object { $_.hostPath } | Where-Object { $_ } | Select-Object -Unique)
        }
    }
    return [pscustomobject]@{
        total  = $procs.Count
        items  = @($items)
        processes = $procs
    }
}

function Get-Wv2UpdaterProcesses {
    return @(Get-Process -Name 'MicrosoftEdgeUpdate' -ErrorAction SilentlyContinue |
             ForEach-Object { [pscustomobject]@{ pid = $_.Id; name = $_.ProcessName } })
}

function Test-Wv2VersionInUse {
    param([Parameter(Mandatory)][string]$VersionDir)
    $dir = $VersionDir.TrimEnd('\')
    return @(Get-Wv2RunningProcesses -InstallRoot $dir).Count -gt 0
}

function Stop-Wv2RunningProcesses {
    <#
      .SYNOPSIS
        关闭正在使用运行时的程序。
      .DESCRIPTION
        先按宿主应用优雅关闭（CloseMainWindow），超时后再终止 msedgewebview2 进程本身。
        绝不碰 EdgeWebView 路径之外的任何进程；返回关掉了什么、还剩什么。
      .PARAMETER Mode
        graceful = 只请宿主自己关，关不掉就报"仍在运行"
        force    = 优雅关闭超时后强制结束（宿主与浏览器进程）
    #>
    param(
        [ValidateSet('graceful', 'force')][string]$Mode = 'graceful',
        [int]$TimeoutSec = 8,
        [switch]$IncludeUpdater,
        [string]$InstallRoot
    )
    $closed = New-Object System.Collections.ArrayList
    $remaining = New-Object System.Collections.ArrayList
    $sum = Get-Wv2RunningSummary -InstallRoot $InstallRoot
    if ($sum.total -eq 0 -and -not $IncludeUpdater) {
        return [pscustomobject]@{ closed = @(); remaining = @(); totalBefore = 0 }
    }

    # 1) 优雅：请宿主应用关窗口（必须用宿主 pid；用 webview 的 pid 会被下面的 -continue 全跳过）
    $hostPids = @($sum.processes | ForEach-Object { $_.hostPid } | Where-Object { $_ } | Sort-Object -Unique)
    $gracefulAsked = New-Object System.Collections.ArrayList   # 请求过优雅关闭的宿主，稍后按是否真的退出记账
    foreach ($p in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        if ($p.Name -eq 'msedgewebview2.exe') { continue }
        if ($hostPids -contains [int]$p.ProcessId) {
            try {
                $proc = Get-Process -Id $p.ProcessId -ErrorAction Stop
                if ($proc.CloseMainWindow()) {
                    [void]$gracefulAsked.Add([pscustomobject]@{ pid = [int]$p.ProcessId; host = $p.Name })
                    Write-Wv2Log ("已请求关闭宿主：$($p.Name) (PID $($p.ProcessId))") 'warn'
                }
            } catch { }
        }
    }
    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $TimeoutSec))
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400
        if ((Get-Wv2RunningSummary -InstallRoot $InstallRoot).total -eq 0) { break }
    }

    # 优雅关闭成功的（进程已退出）记进 closed，结果 JSON 才反映真实情况
    foreach ($g in $gracefulAsked) {
        if (-not (Get-Process -Id $g.pid -ErrorAction SilentlyContinue)) {
            [void]$closed.Add([pscustomobject]@{ pid = $g.pid; host = $g.host; how = 'graceful' })
        }
    }

    $sum2 = Get-Wv2RunningSummary -InstallRoot $InstallRoot
    if ($sum2.total -gt 0 -and $Mode -eq 'force') {
        foreach ($proc in $sum2.processes) {
            if (-not (Get-Process -Id $proc.pid -ErrorAction SilentlyContinue)) { continue }
            try {
                Stop-Process -Id $proc.pid -Force -ErrorAction Stop
                [void]$closed.Add([pscustomobject]@{ pid = $proc.pid; host = $proc.host; how = 'force' })
                Write-Wv2Log ("已强制结束 WebView2 进程 PID $($proc.pid)（宿主 $($proc.host)）") 'warn'
            } catch {
                Write-Wv2Log ("无法结束 PID $($proc.pid)：$($_.Exception.Message)") 'warn'
            }
        }
        Start-Sleep -Milliseconds 600
    }

    if ($IncludeUpdater) {
        foreach ($u in (Get-Wv2UpdaterProcesses)) {
            try {
                Stop-Process -Id $u.pid -Force -ErrorAction Stop
                [void]$closed.Add([pscustomobject]@{ pid = $u.pid; host = 'MicrosoftEdgeUpdate.exe'; how = 'force' })
            } catch { }
        }
    }

    $left = Get-Wv2RunningSummary -InstallRoot $InstallRoot
    foreach ($it in $left.items) { [void]$remaining.Add($it) }
    return [pscustomobject]@{
        closed     = @($closed)
        remaining  = @($remaining)
        totalBefore = $sum.total
        totalAfter = $left.total
    }
}

