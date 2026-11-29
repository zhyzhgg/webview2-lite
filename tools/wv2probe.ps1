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
    lastmode    = ''
    lastversion = ''
    lastharden  = -1
    lastedgecore = -1
    lastblockedge = -1
}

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
        if (-not $exe.StartsWith($appRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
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

    # 上次安装时选的优化项（重装沿用，作者 Edge-Lite 的做法）
    $lastIni = Join-Path $env:ProgramData 'webview2-lite\last-options.ini'
    if (Test-Path -LiteralPath $lastIni) {
        $sec = ''
        foreach ($line in Get-Content -LiteralPath $lastIni) {
            $t = $line.Trim()
            if ($t -match '^\[(.+)\]$') { $sec = $matches[1]; continue }
            if ($sec -eq 'options' -and $t -match '^([^=]+)=(.*)$') {
                $k = $matches[1].Trim(); $v = $matches[2].Trim()
                switch ($k) {
                    'mode'      { $kv.lastmode = $v }
                    'version'   { $kv.lastversion = $v }
                    'harden'    { $kv.lastharden = [int]$v }
                    'edgecore'  { if ($v -eq 'auto') { $kv.lastedgecore = 1 } elseif ($v -eq 'skip') { $kv.lastedgecore = 0 } }
                    'blockedge' { $kv.lastblockedge = [int]$v }
                }
            }
        }
    }
    if ($pv) {
        $kv.registered = $pv
        if (Test-Path -LiteralPath (Join-Path $appRoot $pv)) { $kv.installed = $pv }
    }
} catch { }

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('[probe]')
foreach ($k in $kv.Keys) { $lines.Add("$k=$($kv[$k])") }
$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
[IO.File]::WriteAllText($Out, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.ASCIIEncoding))




