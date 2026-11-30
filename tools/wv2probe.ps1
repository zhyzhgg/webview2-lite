#Requires -Version 5.1
<#
  webview2-lite · 安装器用的轻量探测（不依赖 lib，单文件，供 Inno 在向导页阶段调用）
  输出 key=value 文本，供 Inno Pascal 解析。
#>
param([Parameter(Mandatory)][string]$Out)

$ErrorActionPreference = 'SilentlyContinue'
$kv = [ordered]@{
    running     = 0
    hosts       = ''
    services    = ''
    tasks       = 0
    edgecore    = 0
    hardened    = 0
    registered  = ''
    installed   = ''
    edge        = 0
    edgever     = ''
    portableroot = ''
    portablever  = ''
    lastmode    = ''
    lastversion = ''
    lastharden  = -1
    lastedgecore = -1
    lastblockedge = -1
}

$script:startedAt = Get-Date

try {
    $appRoot = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft\EdgeWebView\Application'

    # 运行中的 WebView2（路径必须落在 EdgeWebView\Application 下）
    $all = Get-CimInstance Win32_Process
    $byId = @{}
    foreach ($p in $all) { $byId[[int]$p.ProcessId] = $p }
    $groups = @{}
    $count = 0
    foreach ($p in $all) {
        if ($p.Name -ne 'msedgewebview2.exe') { continue }
        $exe = $p.ExecutablePath
        if (-not $exe -and $p.CommandLine -and ($p.CommandLine -match '^\s*"([^"]+\.exe)"')) { $exe = $matches[1] }
        if (-not $exe) { continue }
        if (-not $exe.StartsWith($appRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
        $count++
        $cur = [int]$p.ParentProcessId
        $hostName = '(未知宿主)'
        for ($i = 0; $i -lt 8; $i++) {
            if (-not $byId.ContainsKey($cur)) { break }
            $pp = $byId[$cur]
            $cur = [int]$pp.ParentProcessId
            if ($pp.Name -ne 'msedgewebview2.exe') { $hostName = $pp.Name; break }
        }
        if (-not $groups.ContainsKey($hostName)) { $groups[$hostName] = 0 }
        $groups[$hostName]++
    }
    $kv.running = $count
    $kv.hosts = (($groups.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "$($_.Key)($($_.Value))" }) -join ';')

    # ---- 已注册版本（HKLM 32 视图；官方文档的两个检测位置之一）----
    $clientKey = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    try {
        $pv = (Get-ItemProperty -LiteralPath $clientKey -ErrorAction Stop).pv
        if ($pv) { $kv.registered = [string]$pv }
    } catch { }

    # ---- 已装版本目录（取最高版本号；没有就空）----
    try {
        $verDir = Get-ChildItem -LiteralPath $appRoot -Directory -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
                  Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
        if ($verDir) { $kv.installed = $verDir.Name }
    } catch { }

    # ---- 上次安装选项（mode/version/harden/edgecore/blockedge）----
    # 文件是无 BOM UTF-8，5.1 默认按 GBK 读会把中文路径读坏 → 显式 -Encoding UTF8
    try {
        $lastIni = Join-Path $env:ProgramData 'webview2-lite\last-options.ini'
        if (Test-Path -LiteralPath $lastIni) {
            foreach ($line in (Get-Content -LiteralPath $lastIni -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                if ($line -match '^\s*mode\s*=\s*(\S+)\s*$')        { $kv.lastmode = $matches[1] }
                elseif ($line -match '^\s*version\s*=\s*(\S+)\s*$') { $kv.lastversion = $matches[1] }
                elseif ($line -match '^\s*harden\s*=\s*(\d)\s*$')   { $kv.lastharden = [int]$matches[1] }
                elseif ($line -match '^\s*edgecore\s*=\s*(\S+)\s*$') {
                    $kv.lastedgecore = if ($matches[1] -eq 'auto') { 1 } else { 0 }
                }
                elseif ($line -match '^\s*blockedge\s*=\s*(\d)\s*$') { $kv.lastblockedge = [int]$matches[1] }
            }
        }
    } catch { }

    # 服务启动类型（Start=4 即 Disabled）
    $svcParts = @()
    foreach ($n in 'edgeupdate', 'edgeupdatem') {
        $svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\" + $n
        if (-not (Test-Path -LiteralPath $svcKey)) { $svcParts += ($n + ':missing'); continue }
        $start = (Get-ItemProperty -LiteralPath $svcKey -Name Start -ErrorAction SilentlyContinue).Start
        $txt = switch ($start) { 0 { 'Boot' } 1 { 'System' } 2 { 'Automatic' } 3 { 'Manual' } 4 { 'Disabled' } default { "Start=$start" } }
        $svcParts += "$n`:$txt"
    }
    $kv.services = ($svcParts -join ',')

    # Get-ScheduledTask 要 1.7 秒（加载模块 + 枚举全部任务），这里直接数任务目录里的 XML 文件（~50ms）
    $taskDir = Join-Path $env:SystemRoot 'System32\Tasks'
    $kv.tasks = @(Get-ChildItem -LiteralPath $taskDir -File -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -like 'MicrosoftEdgeUpdateTask*' }).Count

    $kv.edgecore = if (Test-Path -LiteralPath (Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft\EdgeCore')) { 1 } else { 0 }

    $hard = 0
    foreach ($d in @(
        (Join-Path ([Environment]::GetEnvironmentVariable('ProgramW6432')) 'Microsoft\EdgeUpdate'),
        (Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft\EdgeUpdate'),
        (Join-Path $env:ProgramData 'Microsoft\EdgeUpdate'))) {
        if (-not $d) { continue }
        if (-not (Test-Path -LiteralPath $d)) { continue }
        try {
            $acl = Get-Acl -LiteralPath $d
            if ($acl -and $acl.AreAccessRulesProtected) { $hard++ }
        } catch {
            # 读不到 ACL（多半是已被 DENY 封堵）——按"已硬化"计，但不做强制断言
            $hard++
        }
    }
    $kv.hardened = $hard

    $clientKey = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
    $pv = $null
    $ck = $base.OpenSubKey($clientKey)
    if ($ck) { $pv = $ck.GetValue('pv', $null); $ck.Close() }
    # 系统 Edge 是否还在（决定 EdgeCore 去留与"删除/只禁用"的默认值）
    $edgeKey = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}'
    $ek = $base.OpenSubKey($edgeKey)
    if ($ek) {
        $edgePv = $ek.GetValue('pv', $null)
        $ek.Close()
        if ($edgePv) { $kv.edge = 1; $kv.edgever = [string]$edgePv }
    }
    $base.Close()
    $edgeExe = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft\Edge\Application\msedge.exe'
    if (Test-Path -LiteralPath $edgeExe) { $kv.edge = 1 }

    # 便携 Edge：先看上次记住的路径，再从系统盘顶层目录里找 <根>[\<子>]\Edge\<ver>\msedge.dll
    $candRoots = New-Object System.Collections.ArrayList
    $lastIni0 = Join-Path $env:ProgramData 'webview2-lite\last-options.ini'
    if (Test-Path -LiteralPath $lastIni0) {
        foreach ($line in (Get-Content -LiteralPath $lastIni0 -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*edgeroot\s*=\s*(.+)$') { [void]$candRoots.Add($matches[1].Trim()); break }
        }
    }
    foreach ($d in (Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match 'Edge|App|Apps|Portable|Tools' })) {
        [void]$candRoots.Add($d.FullName)
    }
    foreach ($c in $candRoots) {
        if ([string]::IsNullOrWhiteSpace($c) -or -not (Test-Path -LiteralPath $c)) { continue }
        $edgeDirs = New-Object System.Collections.ArrayList
        $direct = Join-Path $c 'Edge'
        if (Test-Path -LiteralPath $direct) { [void]$edgeDirs.Add($direct) }
        foreach ($e in (Get-ChildItem -LiteralPath $c -Directory -Recurse -Depth 2 -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -eq 'Edge' })) { [void]$edgeDirs.Add($e.FullName) }
        foreach ($ed in $edgeDirs) {
            $verDir = Get-ChildItem -LiteralPath $ed -Directory -ErrorAction SilentlyContinue |
                      Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' -and (Test-Path -LiteralPath (Join-Path $_.FullName 'msedge.dll')) } |
                      Sort-Object Name -Descending | Select-Object -First 1
            if ($verDir) { $kv.portableroot = (Split-Path -Parent $ed); $kv.portablever = $verDir.Name; break }
        }
        if ($kv.portablever) { break }
    }
} catch { }

$kv.elapsedMs = [int]((Get-Date) - $script:startedAt).TotalMilliseconds

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('[probe]')
foreach ($k in $kv.Keys) { $lines.Add("$k=$($kv[$k])") }
$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
[IO.File]::WriteAllText($Out, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))




