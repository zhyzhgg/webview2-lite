#Requires -Version 5.1
<#
  webview2-lite · 公共常量与工具
  被 build.ps1 / tools/wv2lite.ps1 共同 dot-source。
  约定：只放"到处都要用"的东西，具体业务逻辑放各自 lib。
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ---------- 常量 ----------
$script:Wv2ProductName   = 'WebView2 Lite Runtime'
$script:Wv2ProductFull   = 'Microsoft Edge WebView2 Runtime (Lite, unofficial)'
$script:Wv2Publisher     = 'webview2-lite (unofficial)'
$script:Wv2ClientGuid    = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'   # WebView2 Runtime
$script:Wv2EdgeGuid      = '{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}'   # Edge Stable
$script:Wv2PolicyKey     = 'SOFTWARE\Policies\Microsoft\EdgeUpdate'
$script:Wv2ClientsKey    = 'SOFTWARE\Microsoft\EdgeUpdate\Clients'
# 允许测试/面板把状态目录挪走（默认 %ProgramData%\webview2-lite）
$script:Wv2Quiet        = $false
$script:Wv2StateDir      = if ($env:WV2_STATE_DIR) { $env:WV2_STATE_DIR } else { Join-Path $env:ProgramData 'webview2-lite' }

function Get-Wv2EdgeWebViewRoot {
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if ([string]::IsNullOrWhiteSpace($pf86)) { $pf86 = 'C:\Program Files (x86)' }
    Join-Path $pf86 'Microsoft\EdgeWebView'
}

function Get-Wv2ApplicationRoot {
    Join-Path (Get-Wv2EdgeWebViewRoot) 'Application'
}

function Get-Wv2RepoRoot {
    # lib → build → repo
    Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
}

function Test-Wv2Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------- 日志 ----------
$script:Wv2LogFile = $null
$script:Wv2LogLines = New-Object System.Collections.ArrayList

function Initialize-Wv2Log {
    param([string]$Path)
    if ($Path) {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $script:Wv2LogFile = $Path
    }
}

function Write-Wv2Log {
    param(
        [string]$Message,
        [ValidateSet('info', 'ok', 'warn', 'err', 'step')][string]$Level = 'info'
    )
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $line  = '[{0}] [{1,-4}] {2}' -f $stamp, $Level.ToUpper(), $Message
    [void]$script:Wv2LogLines.Add($line)
    if ($script:Wv2LogFile) {
        Add-Content -LiteralPath $script:Wv2LogFile -Value $line -Encoding UTF8
    }
    if ($script:Wv2Quiet) { return }   # -Quiet：只落日志文件，不刷控制台
    switch ($Level) {
        'ok'   { Write-Host $line -ForegroundColor Green }
        'warn' { Write-Host $line -ForegroundColor Yellow }
        'err'  { Write-Host $line -ForegroundColor Red }
        'step' { Write-Host $line -ForegroundColor Cyan }
        default { Write-Host $line }
    }
}

function Test-Wv2HardLinkSafe {
    <#
      .SYNOPSIS
        判断"能不能对这个目录里的文件做 takeown/icacls（夺所有权、改 ACL）"。
      .DESCRIPTION
        硬链接共享同一个 MFT 记录，属主与 ACL 也随之共享（本机已验证：给 a 加 deny，b 立刻也有）。
        所以如果目录里的文件有别名落在受保护目录（%SystemRoot%、Program Files 等，例如系统组件的
        WinSxS 投影），对它 takeown/icacls 就等于改写**系统组件**的权限——这是不可接受的副作用。
        这里抽查少量文件，只要发现别名落在受保护前缀内，就判定"不安全"，调用方应放弃夺权重试。
      .OUTPUTS
        Safe（布尔）/ Reason（不安全原因）/ Aliases（抽查到的别名）
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$ProtectedPrefix,
        [int]$Sample = 5
    )
    $result = [pscustomobject]@{ Safe = $true; Reason = ''; Aliases = @() }
    if (-not (Test-Path -LiteralPath $Path)) { return $result }

    if (-not $ProtectedPrefix) {
        $ProtectedPrefix = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}) |
                           Where-Object { $_ } | Select-Object -Unique
    }
    $files = @(Get-ChildItem -LiteralPath $Path -File -ErrorAction SilentlyContinue | Select-Object -First $Sample)
    foreach ($f in $files) {
        $aliases = @(& fsutil.exe hardlink list $f.FullName 2>&1 | Where-Object { $_ })
        if ($aliases.Count -le 1) { continue }
        $root = ([IO.Path]::GetPathRoot($f.FullName)).TrimEnd('\')
        foreach ($a in $aliases) {
            # fsutil 输出的是卷相对路径（\Windows\...），补回盘符再比较
            $full = if ($a.StartsWith('\')) { $root + $a } else { $a }
            foreach ($p in $ProtectedPrefix) {
                if ($full.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) {
                    $result.Safe = $false
                    $result.Reason = "硬链别名落在受保护目录：$full"
                    $result.Aliases = $aliases
                    return $result
                }
            }
        }
    }
    return $result
}

function Get-Wv2Prop {
    <#
      .SYNOPSIS
        安全取属性：对象没有该属性（老版 undo 文件就是这种情况）时返回默认值，
        避免 Set-StrictMode -Version 2.0 下直接抛 PropertyNotFoundException。
    #>
    param($Object, [Parameter(Mandatory)][string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if (-not $Object.PSObject.Properties[$Name]) { return $Default }
    $v = $Object.$Name
    if ($null -eq $v) { return $Default }
    return $v
}

# ---------- JSON ----------
function Write-Wv2Json {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = $Object | ConvertTo-Json -Depth 12
    # UTF-8 无 BOM，LF
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($Path, $json + "`n", $utf8)
}

function Read-Wv2Json {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "找不到 JSON：$Path" }
    return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

# ---------- 结果对象（安装器/面板共用契约） ----------
function New-Wv2Result {
    param([string]$Action = 'install', [string]$Version = '')
    [pscustomobject]@{
        schemaVersion   = 1
        tool            = 'webview2-lite'
        action          = $Action
        status          = 'failed'          # ok | up-to-date | failed | cancelled
        version         = $Version
        previousVersion = $null
        installedPath   = $null
        mode            = $null
        running         = @()
        closed          = @()
        optimize        = $null
        harden          = $null
        changed         = $null
        undoPath        = $null
        removedVersions = @()      # 被清掉的旧版本目录（各返回路径都应有，StrictMode 下缺属性会抛）
        errors          = @()
        logPath         = $null
        finishedAt      = $null
    }
}

function Complete-Wv2Result {
    param(
        [Parameter(Mandatory)]$Result,
        [string]$ResultPath,
        [int]$ExitCode = 0
    )
    $Result.finishedAt = (Get-Date).ToString('o')
    $Result.logPath = $script:Wv2LogFile
    if ($ResultPath) { Write-Wv2Json -Path $ResultPath -Object $Result }
    return $ExitCode
}

# ---------- 档案（保留清单） ----------
function Get-Wv2Profile {
    param([string]$ProfilePath, [Parameter(Mandatory)][string]$Version)
    if (-not $ProfilePath) {
        # 仓库布局：<repo>\build\profiles\lite.json
        # 已装布局：<app>\litesetup\lib\..\profiles\lite.json（安装器就是这么铺的）
        $cands = @(
            (Join-Path (Get-Wv2RepoRoot) 'build\profiles\lite.json'),
            (Join-Path $PSScriptRoot '..\profiles\lite.json'),
            (Join-Path $PSScriptRoot 'lite.json')
        )
        foreach ($c in $cands) {
            if (Test-Path -LiteralPath $c) { $ProfilePath = [IO.Path]::GetFullPath($c); break }
        }
        if (-not $ProfilePath) { $ProfilePath = $cands[0] }
    }
    if (-not (Test-Path -LiteralPath $ProfilePath)) { throw "找不到保留清单：$ProfilePath" }
    $p = Read-Wv2Json -Path $ProfilePath
    $p | Add-Member -NotePropertyName version -NotePropertyValue $Version -Force
    foreach ($f in $p.files) {
        if ($f.rel -eq '<ver>.manifest') { $f | Add-Member -NotePropertyName 'target' -NotePropertyValue ($Version + '.manifest') -Force }
        else { $f | Add-Member -NotePropertyName 'target' -NotePropertyValue $f.rel -Force }
    }
    return $p
}

function Format-Wv2Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

