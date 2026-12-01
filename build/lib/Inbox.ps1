# Inbox.ps1 —— 与系统自带的 inbox WebView2 组件共用文件（"三合一"模式）
#
# 背景（2026-11-30 实测）：
#   · `C:\Windows\System32\Microsoft-Edge-WebView` 里的 257 个文件全部是 WinSxS 组件的硬链接投影；
#   · 文件属主是 TrustedInstaller，管理员只有 ReadAndExecute ⇒ **建不了硬链接**（拒绝访问）；
#   · 但**单文件符号链接不需要目标写权限**，管理员即可创建；
#   · 实测把便携 Edge / 运行时的文件换成指向 WinSxS 的符号链接后，Chromium 沙箱正常：
#     `RendererAppContainer=true`，`NtCreateSection` 白名单按**解析后的 WinSxS 真实路径**放行。
#
# 因此本模块只做符号链接（绝不 takeown / icacls /T / 改属性）。
# 代价：版本被钉在 inbox 版本（落后 stable 1~2 个月）；LCU 换组件或跑 dism 清理后链接会断，需要"重新对齐"。

function Get-Wv2InboxRoot {
    if ($env:WV2_INBOX_ROOT) { return $env:WV2_INBOX_ROOT }
    return (Join-Path $env:SystemRoot 'System32\Microsoft-Edge-WebView')
}

function Get-Wv2WinSxSRoot {
    if ($env:WV2_SXS_ROOT) { return $env:WV2_SXS_ROOT }
    return (Join-Path $env:SystemRoot 'WinSxS')
}

function Get-Wv2InboxVersion {
    <# 从 inbox 目录里的 <ver>.manifest 文件名取 Edge 版本；拿不到返回空串 #>
    param([string]$InboxRoot)
    if (-not $InboxRoot) { $InboxRoot = Get-Wv2InboxRoot }
    if (-not (Test-Path -LiteralPath $InboxRoot)) { return '' }
    $m = @(Get-ChildItem -LiteralPath $InboxRoot -Filter '*.manifest' -File -ErrorAction SilentlyContinue)
    if ($m.Count -ne 1) { return '' }
    return $m[0].BaseName
}

function Resolve-Wv2InboxComponent {
    <# 找到承载该 Edge 版本的 WinSxS 组件目录（目录名里的版本是 OS 组件版本，不是 Edge 版本） #>
    param([string]$InboxRoot, [string]$Version, [string]$ComponentRoot)
    if (-not $InboxRoot)    { $InboxRoot = Get-Wv2InboxRoot }
    if (-not $Version)      { $Version = Get-Wv2InboxVersion -InboxRoot $InboxRoot }
    if (-not $ComponentRoot) { $ComponentRoot = Get-Wv2WinSxSRoot }
    if (-not $Version -or -not (Test-Path -LiteralPath $ComponentRoot)) { return '' }

    $manifest = $Version + '.manifest'
    $dirs = @(Get-ChildItem -LiteralPath $ComponentRoot -Directory -Filter 'amd64_microsoft-edge-webview_*' -ErrorAction SilentlyContinue |
              Sort-Object Name -Descending)
    foreach ($d in $dirs) {
        if (Test-Path -LiteralPath (Join-Path $d.FullName $manifest)) { return $d.FullName }
    }
    return ''
}

function Test-Wv2Elevated {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p  = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Test-Wv2InboxRelPath {
    <# 在给定根目录里按相对路径找文件；兼容 `<ver>.manifest` 占位符 #>
    param([string]$Root, [string]$RelPath, [string]$Version)
    $rel = if ($RelPath -eq '<ver>.manifest') { $Version + '.manifest' } else { $RelPath }
    $full = Join-Path $Root $rel
    if (Test-Path -LiteralPath $full) { return $full }
    return ''
}

function Test-Wv2SymlinkCreate {
    <# 探针：能不能在临时目录里对 inbox 的文件建符号链接（决定本机能否用三合一） #>
    param([string]$InboxRoot)
    if (-not $InboxRoot) { $InboxRoot = Get-Wv2InboxRoot }
    $res = [pscustomobject]@{ Ok = $false; Reason = '' }
    $probe = Join-Path $InboxRoot 'msedge.dll'
    if (-not (Test-Path -LiteralPath $probe)) { $probe = Get-ChildItem -LiteralPath $InboxRoot -File -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { $_.FullName } }
    if (-not $probe) { $res.Reason = 'inbox 目录里没有可用于探针的文件'; return $res }

    $tmp = Join-Path $env:TEMP ('wv2lnk-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null
        $link = Join-Path $tmp 'probe.dll'
        try {
            New-Item -ItemType SymbolicLink -Path $link -Target $probe -ErrorAction Stop | Out-Null
        } catch {
            $res.Reason = '创建符号链接失败：' + $_.Exception.Message
            return $res
        }
        $i = Get-Item -LiteralPath $link -Force -ErrorAction SilentlyContinue
        if ($i -and $i.LinkType -eq 'SymbolicLink') { $res.Ok = $true }
        else { $res.Reason = '链接创建后未识别为 SymbolicLink' }
    } catch {
        $res.Reason = $_.Exception.Message
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $res
}

function Get-Wv2InboxInfo {
    <#
      .SYNOPSIS
        报告 inbox 组件的状态，供 `-Action Inbox` 与面板做判断（全部只读）。
      .OUTPUTS
        ok / reason / elevated / inboxRoot / version / componentDir / fileCount / sizeMiB /
        complete / missingCore / profileFileCount / missingProfile / symlinkOk / symlinkReason
    #>
    param(
        [string]$InboxRoot,
        [string]$ComponentRoot,
        [string]$ProfilePath,
        [switch]$SkipProbe
    )
    if (-not $InboxRoot) { $InboxRoot = Get-Wv2InboxRoot }
    $r = [pscustomobject]@{
        ok               = $false
        reason           = ''
        elevated         = (Test-Wv2Elevated)
        inboxRoot        = $InboxRoot
        version          = ''
        componentDir     = ''
        fileCount        = 0
        sizeMiB          = 0
        complete         = $false
        missingCore      = @()
        profileFileCount = 0
        missingProfile   = @()
        symlinkOk        = $false
        symlinkReason    = ''
    }
    if (-not (Test-Path -LiteralPath $InboxRoot)) { $r.reason = 'inbox 目录不存在（系统可能被精简过）'; return $r }

    $r.version = Get-Wv2InboxVersion -InboxRoot $InboxRoot
    if (-not $r.version) { $r.reason = 'inbox 目录里没有唯一的 <ver>.manifest，无法判定版本'; return $r }

    $r.componentDir = Resolve-Wv2InboxComponent -InboxRoot $InboxRoot -Version $r.version -ComponentRoot $ComponentRoot
    if (-not $r.componentDir) { $r.reason = '找不到承载该版本的 WinSxS 组件目录'; return $r }

    $files = @(Get-ChildItem -LiteralPath $InboxRoot -Recurse -File -Force -ErrorAction SilentlyContinue)
    $r.fileCount = $files.Count
    $r.sizeMiB   = [math]::Round((($files | Measure-Object Length -Sum).Sum / 1MB), 1)

    $core = @('msedge.dll', 'msedgewebview2.exe', 'resources.pak', 'EBWebView\x64\EmbeddedBrowserWebView.dll')
    $r.missingCore = @($core | Where-Object { -not (Test-Wv2InboxRelPath -Root $InboxRoot -RelPath $_ -Version $r.version) })
    $r.complete = ($r.missingCore.Count -eq 0)

    $profile = Get-Wv2Profile -ProfilePath $ProfilePath -Version $r.version
    $r.profileFileCount = $profile.fileCount
    $r.missingProfile = @(@($profile.files) | Where-Object {
            -not (Test-Wv2InboxRelPath -Root $InboxRoot -RelPath $_.target -Version $r.version)
        } | ForEach-Object { $_.rel })

    if (-not $SkipProbe) {
        $p = Test-Wv2SymlinkCreate -InboxRoot $InboxRoot
        $r.symlinkOk = $p.Ok
        $r.symlinkReason = $p.Reason
    }

    $r.ok = ($r.complete -and ($r.missingProfile.Count -eq 0) -and ($SkipProbe -or $r.symlinkOk))
    if (-not $r.ok -and -not $r.reason) {
        if ($r.missingCore.Count)      { $r.reason = 'inbox 缺少核心文件：' + ($r.missingCore -join ', ') }
        elseif ($r.missingProfile.Count) { $r.reason = ('inbox 缺少 {0} 个运行时文件' -f $r.missingProfile.Count) }
        elseif (-not $SkipProbe -and -not $r.symlinkOk) { $r.reason = '无法建立符号链接：' + $r.symlinkReason }
    }
    return $r
}

function Get-Wv2InboxMarkerPath {
    param([string]$InstallRoot, [string]$Version)
    if (-not $InstallRoot) { $InstallRoot = Get-Wv2ApplicationRoot }
    return (Join-Path (Join-Path $InstallRoot $Version) '.inbox-link.json')
}

function Read-Wv2InboxMarker {
    param([string]$InstallRoot, [string]$Version)
    $p = Get-Wv2InboxMarkerPath -InstallRoot $InstallRoot -Version $Version
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Install-Wv2InboxLinkedRuntime {
    <#
      .SYNOPSIS
        把运行时版本目录搭成"指向 inbox（WinSxS）的单文件符号链接"，0 字节新增。
      .DESCRIPTION
        只建符号链接：不 takeown、不 icacls、不改属性（目标文件的 ACL 由系统组件持有）。
        需要管理员权限（SeCreateSymbolicLinkPrivilege）。未提权且非 WhatIf 时返回 status='needs-admin'。
      .OUTPUTS
        status = ok | planned | needs-admin | missing-source | failed | up-to-date
    #>
    param(
        [Parameter(Mandatory)][string]$Version,
        [string]$InboxRoot,
        [string]$ComponentDir,
        [string]$InstallRoot,
        [string]$ProfilePath,
        [switch]$SkipRegistry,
        [switch]$WhatIf
    )
    if (-not $InboxRoot)  { $InboxRoot = Get-Wv2InboxRoot }
    if (-not $InstallRoot) { $InstallRoot = Get-Wv2ApplicationRoot }
    if (-not $ComponentDir) { $ComponentDir = Resolve-Wv2InboxComponent -InboxRoot $InboxRoot -Version $Version }

    $result = [pscustomobject]@{
        status      = 'failed'
        version     = $Version
        inboxRoot   = $InboxRoot
        componentDir = $ComponentDir
        linked      = @()
        missing     = @()
        failed      = @()
        needsAdmin  = $false
        installedPath = ''
    }
    if (-not (Test-Path -LiteralPath $InboxRoot)) { $result.status = 'missing-source'; return $result }
    if (-not $ComponentDir -or -not (Test-Path -LiteralPath $ComponentDir)) {
        # 没有组件目录就没法建『版本锁定』的链接（指向 System32 会随 LCU 混版）
        $result.status = 'missing-source'
        return $result
    }

    $profile = Get-Wv2Profile -ProfilePath $ProfilePath -Version $Version
    $target  = Join-Path $InstallRoot $Version
    $result.installedPath = $target

    # 先算清单（WhatIf 也要能出计划）
    $plan = foreach ($f in $profile.files) {
        # 目标必须是**承载该版本的 WinSxS 组件目录**，不能指 System32 投影：
        # 后者随 LCU 换新 inode，会让链接瞬间跟到新版本，而浏览器真实文件还停在旧版 → 混版崩溃
        $src = Test-Wv2InboxRelPath -Root $ComponentDir -RelPath $f.target -Version $Version
        [pscustomobject]@{ rel = $f.target; src = $src; dst = (Join-Path $target $f.target) }
    }
    $plan = @($plan)
    $result.missing = @($plan | Where-Object { -not $_.src } | ForEach-Object { $_.rel })
    if ($result.missing.Count -gt 0) { $result.status = 'missing-source'; return $result }

    if ($WhatIf) {
        $result.linked = @($plan | ForEach-Object { $_.rel })
        $result.status = 'planned'
        return $result
    }
    if (-not (Test-Wv2Elevated)) {
        $result.status = 'needs-admin'
        $result.needsAdmin = $true
        return $result
    }

    # 已是同版本同源的就跳过（幂等）
    $marker = Read-Wv2InboxMarker -InstallRoot $InstallRoot -Version $Version
    if ($marker -and $marker.inboxVersion -eq $Version -and $marker.componentDir -eq $ComponentDir) {
        $allOk = $true
        foreach ($p in $plan) {
            $i = Get-Item -LiteralPath $p.dst -Force -ErrorAction SilentlyContinue
            if (-not $i -or $i.LinkType -ne 'SymbolicLink') { $allOk = $false; break }
        }
        if ($allOk) { $result.linked = @($plan | ForEach-Object { $_.rel }); $result.status = 'up-to-date'; return $result }
    }

    foreach ($p in $plan) {
        try {
            $dir = Split-Path -Parent $p.dst
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            if (Test-Path -LiteralPath $p.dst) { Remove-Item -LiteralPath $p.dst -Force -ErrorAction Stop }
            New-Item -ItemType SymbolicLink -Path $p.dst -Target $p.src -ErrorAction Stop | Out-Null
            $result.linked += $p.rel
        } catch {
            $result.failed += ($p.rel + ' → ' + $_.Exception.Message)
        }
    }

    if ($result.failed.Count -gt 0) { $result.status = 'failed'; return $result }

    if (-not $SkipRegistry) {
        try { Write-Wv2ClientRegistry -Version $Version -Location $InstallRoot } catch {
            Write-Wv2Log ('写注册表失败：' + $_.Exception.Message) 'warn'
        }
    }

    Write-Wv2InboxMarker -InstallRoot $InstallRoot -Version $Version -ComponentDir $ComponentDir `
        -Linked $result.linked.Count -InboxRoot $InboxRoot | Out-Null
    $result.status = 'ok'
    return $result
}

function Write-Wv2InboxMarker {
    param(
        [string]$InstallRoot, [string]$Version, [string]$ComponentDir,
        [int]$Linked = 0, [string]$InboxRoot = ''
    )
    $p = Get-Wv2InboxMarkerPath -InstallRoot $InstallRoot -Version $Version
    $obj = [pscustomobject]@{
        schemaVersion = 1
        mode          = 'inbox-symlink'
        inboxVersion  = $Version
        componentDir  = $ComponentDir
        inboxRoot     = $InboxRoot
        linked        = $Linked
        linkedAt      = (Get-Date).ToString('o')
    }
    Write-Wv2Json -Path $p -Object $obj
    return $p
}

function Test-Wv2InboxLinkIntegrity {
    <#
      .SYNOPSIS
        校验"三合一"目录是否仍然有效（面板启动时调一次，只读）。
      .OUTPUTS
        ok / reason / marker / inboxVersion / deployedVersion
    #>
    param([string]$InstallRoot, [string]$Version, [string]$InboxRoot, [string]$ProfilePath)
    if (-not $InstallRoot) { $InstallRoot = Get-Wv2ApplicationRoot }
    if (-not $InboxRoot)   { $InboxRoot = Get-Wv2InboxRoot }

    $res = [pscustomobject]@{ ok = $false; reason = ''; marker = $null; inboxVersion = ''; deployedVersion = $Version }
    $curInbox = Get-Wv2InboxVersion -InboxRoot $InboxRoot
    $res.inboxVersion = $curInbox

    if (-not $Version) {
        # 没有显式给版本：取 Application 下的最高版本目录
        $appRoot = $InstallRoot
        if (Test-Path -LiteralPath $appRoot) {
            $dirs = @(Get-ChildItem -LiteralPath $appRoot -Directory -ErrorAction SilentlyContinue |
                      Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } | Sort-Object Name -Descending)
            if ($dirs.Count) { $Version = $dirs[0].Name; $res.deployedVersion = $Version }
        }
    }
    if (-not $Version) { $res.reason = '找不到已部署的运行时版本目录'; return $res }

    $marker = Read-Wv2InboxMarker -InstallRoot $InstallRoot -Version $Version
    $res.marker = $marker
    if (-not $marker) { $res.reason = '该版本不是"三合一"模式（没有 .inbox-link.json）'; return $res }

    if ($curInbox -and $marker.inboxVersion -ne $curInbox) {
        $res.reason = ('系统组件版本已变（部署 {0} → 当前 {1}），需要重新对齐' -f $marker.inboxVersion, $curInbox)
        return $res
    }
    if (-not (Test-Path -LiteralPath $marker.componentDir)) {
        $res.reason = 'WinSxS 组件目录已被清理（链接已断），需要重新对齐'
        return $res
    }

    $profile = Get-Wv2Profile -ProfilePath $ProfilePath -Version $Version
    $broken = @()
    foreach ($f in $profile.files) {
        $dst = Join-Path (Join-Path $InstallRoot $Version) $f.target
        $i = Get-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
        if (-not $i -or $i.LinkType -ne 'SymbolicLink') { $broken += $f.target; continue }
        $t = @($i.Target) | Select-Object -First 1
        if (-not $t -or -not (Test-Path -LiteralPath $t)) { $broken += $f.target }
    }
    if ($broken.Count) { $res.reason = ('{0} 个链接已失效，需要重新对齐' -f $broken.Count); return $res }

    $res.ok = $true
    return $res
}