#Requires -Version 5.1
<#
  webview2-lite · 联动模式（去重）
  把 WebView2 版本目录里的 26 个文件做成指向便携 Edge 同版本目录的硬链接，
  另外 2 个（被 Edge 侧瘦身删掉的）从随包 fallback 目录实拷。
  收益：509.8 MiB → 约 5.5 MiB；代价：必须与便携 Edge 同卷、同版本。
#>

function Initialize-Wv2HardLinkApi {
    if ('Wv2.Native' -as [type]) { return }
    Add-Type -Namespace Wv2 -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode, SetLastError=true)]
public static extern bool CreateHardLinkW(string lpFileName, string lpExistingFileName, System.IntPtr lpSecurityAttributes);
'@
}

function New-Wv2HardLink {
    param([Parameter(Mandatory)][string]$Link, [Parameter(Mandatory)][string]$Target)
    Initialize-Wv2HardLinkApi
    if (-not [Wv2.Native]::CreateHardLinkW($Link, $Target, [IntPtr]::Zero)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw ("创建硬链接失败（Win32 $code）：$Link ← $Target")
    }
}

function Get-Wv2VolumeRoot {
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    return $root.TrimEnd('\').ToUpperInvariant()
}

function Get-Wv2HardLinkCount {
    param([Parameter(Mandatory)][string]$Path)
    $out = & fsutil.exe hardlink list $Path 2>&1
    if ($LASTEXITCODE -ne 0) { return 0 }
    return @($out | Where-Object { $_ -and $_.Trim() }).Count
}

function Resolve-Wv2EdgeVersionDir {
    <#
      .SYNOPSIS
        在便携包根 / Edge 目录 / 版本目录三种输入下，定位到 Edge\<ver>\ 这一层。
    #>
    param([Parameter(Mandatory)][string]$EdgeRoot, [Parameter(Mandatory)][string]$Version)
    if (-not (Test-Path -LiteralPath $EdgeRoot)) { throw "便携包路径不存在：$EdgeRoot" }
    $candidates = @(
        $EdgeRoot
        (Join-Path $EdgeRoot $Version)
        (Join-Path (Join-Path $EdgeRoot 'Edge') $Version)
    )
    foreach ($c in $candidates) {
        if ((Test-Path -LiteralPath (Join-Path $c 'msedge.dll')) -and ((Split-Path -Leaf $c) -eq $Version)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    # 兜底：只要 msedge.dll 在，允许用目录名与版本不一致的情况（仅提示）
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath (Join-Path $c 'msedge.dll')) {
            Write-Wv2Log ("注意：Edge 版本目录名与目标版本不一致（目录名 $((Split-Path -Leaf $c))，目标 $Version）" ) 'warn'
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    throw "找不到 Edge 版本目录：$EdgeRoot（期望 …\Edge\$Version\msedge.dll）"
}

function Resolve-Wv2EdgeRootAuto {
    <#
      .SYNOPSIS
        自动找"含同版本 Edge 的便携包根"（即 <根>\Edge\<ver>\msedge.dll 或 <根>\<ver>\msedge.dll）。
      .DESCRIPTION
        先看上次记住的路径，再扫几个常见位置与各盘的顶层目录；找不到就返回 $null（调用方降级为完整副本）。
    #>
    param([Parameter(Mandatory)][string]$Version, [string]$InstallRoot)
    # 安装器调用时不会传 -InstallRoot（它只知道 -Link auto），这里必须自己补默认值，
    # 否则 $wantVol 恒为 $null，同卷优先形同虚设
    if (-not $InstallRoot) { $InstallRoot = Get-Wv2ApplicationRoot }
    $cands = New-Object System.Collections.Generic.List[string]

    $saved = Join-Path $script:Wv2StateDir 'last-options.ini'
    if (Test-Path -LiteralPath $saved) {
        foreach ($line in (Get-Content -LiteralPath $saved -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*edgeroot\s*=\s*(.+)$') { $cands.Add($matches[1].Trim()); break }
        }
    }
    foreach ($base in @($env:SystemDrive + '\Apps', $env:SystemDrive + '\App', $env:SystemDrive + '\Edge',
                        $env:SystemDrive + '\Program Files\Edge_Portable', (Join-Path $env:USERPROFILE 'Apps'))) {
        if ($base) { $cands.Add($base) }
    }
    # 只在固定磁盘的顶层目录里找，且只挑名字像 Edge 容器的目录：
    # 全盘递归扫描既慢又可能卡在断开的网络盘上。
    foreach ($drive in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        if ($drive.Root -notmatch '^[A-Za-z]:\\$') { continue }
        try { if ((New-Object IO.DriveInfo($drive.Root)).DriveType -ne 'Fixed') { continue } } catch { continue }
        foreach ($d in (Get-ChildItem -LiteralPath $drive.Root -Directory -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -match 'Edge|App|Apps|Portable|Tools' })) { $cands.Add($d.FullName) }
    }

    # 跨卷的候选即使命中也没用（建不了硬链接），先记下来当兜底
    $fallback = $null
    $wantVol = if ($InstallRoot) { Get-Wv2VolumeRoot -Path $InstallRoot } else { $null }

    foreach ($c in $cands) {
        if ([string]::IsNullOrWhiteSpace($c) -or -not (Test-Path -LiteralPath $c)) { continue }
        $edgeDirs = New-Object System.Collections.ArrayList
        $direct = Join-Path $c 'Edge'
        if (Test-Path -LiteralPath $direct) { [void]$edgeDirs.Add($direct) }
        foreach ($e in (Get-ChildItem -LiteralPath $c -Directory -Recurse -Depth 2 -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -eq 'Edge' })) { [void]$edgeDirs.Add($e.FullName) }
        foreach ($ed in $edgeDirs) {
            if (Test-Path -LiteralPath (Join-Path (Join-Path $ed $Version) 'msedge.dll')) {
                $root = Split-Path -Parent $ed
                if (-not $wantVol -or (Get-Wv2VolumeRoot -Path $root) -eq $wantVol) {
                    Write-Wv2Log ("自动找到同版本便携 Edge：{0}" -f $root) 'ok'
                    return $root
                }
                if (-not $fallback) { $fallback = $root }
            }
        }
        if (Test-Path -LiteralPath (Join-Path (Join-Path $c $Version) 'msedge.dll')) {
            if (-not $wantVol -or (Get-Wv2VolumeRoot -Path $c) -eq $wantVol) {
                Write-Wv2Log ("自动找到同版本便携 Edge：{0}" -f $c) 'ok'
                return $c
            }
            if (-not $fallback) { $fallback = $c }
        }
    }
    if ($fallback) {
        Write-Wv2Log ("只找到跨卷的便携 Edge：{0}（无法建硬链接，将由上层降级为完整副本）" -f $fallback) 'warn'
        return $fallback
    }
    return $null
}

function Expand-Wv2FallbackFromZip {
    <#
      .SYNOPSIS
        从 Edge 载荷 zip 里直接抽出"必须实拷"的那几个文件（默认 msedgewebview2.exe、Locales\zh-TW.pak）。
      .DESCRIPTION
        面板更新完 Edge 后会瘦身，把这几个文件删掉；手边没有安装包时，直接给 zip 让它自己取，
        就不必先下一个 187 MB 的安装包。
    #>
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)]$Profile,
        [Parameter(Mandatory)][string]$OutDir
    )
    if (-not (Test-Path -LiteralPath $ZipPath)) { throw "载荷 zip 不存在：$ZipPath" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $wanted = @($Profile.files | Where-Object { $_.linkMode -eq 'copy' } | ForEach-Object { $_.target })
    $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $got = New-Object System.Collections.ArrayList
        foreach ($e in $zip.Entries) {
            $full = ($e.FullName -replace '/', '\')
            if ($full -notmatch ('(^|\\)' + [regex]::Escape($Version) + '\\')) { continue }
            $idx = $full.IndexOf($Version + '\', [StringComparison]::OrdinalIgnoreCase)
            if ($idx -lt 0) { continue }
            $rel = $full.Substring($idx + $Version.Length + 1)
            if (-not $rel -or $wanted -notcontains $rel) { continue }
            $dst = Join-Path $OutDir $rel
            $dstDir = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
            [void][IO.Compression.ZipFileExtensions]::ExtractToFile($e, $dst, $true)
            [void]$got.Add($rel)
        }
        $missing = @($wanted | Where-Object { $got -notcontains $_ })
        if ($missing.Count -gt 0) {
            throw ("zip 里缺少 fallback 文件：{0}（检查版本号是否与 zip 匹配）" -f ($missing -join ', '))
        }
        Write-Wv2Log ("已从 zip 取出 {0} 个需实拷的文件" -f $got.Count) 'ok'
        return $OutDir
    } finally { $zip.Dispose() }
}

function Install-Wv2LinkedRuntime {
    <#
      .SYNOPSIS
        用硬链接把 WebView2 版本目录"搭"到便携 Edge 的同版本目录上。
      .PARAMETER FallbackDir
        随包附带的 fallback 目录（含 msedgewebview2.exe、Locales\zh-TW.pak 这类 Edge 侧被删掉的文件）。
      .OUTPUTS
        结果对象：status / linked / copied / missing / sameVolume / installedPath
    #>
    param(
        [Parameter(Mandatory)][string]$EdgeRoot,
        [Parameter(Mandatory)][string]$Version,
        [string]$InstallRoot,
        [string]$FallbackDir,
        [string]$ProfilePath,
        [switch]$Force,
        [switch]$SkipRegistry,
        [switch]$WhatIf
    )
    if (-not $InstallRoot) { $InstallRoot = (Get-Wv2ApplicationRoot) }
    $profile = Get-Wv2Profile -ProfilePath $ProfilePath -Version $Version
    $src = Resolve-Wv2EdgeVersionDir -EdgeRoot $EdgeRoot -Version $Version
    $target = Join-Path $InstallRoot $Version
    $result = [pscustomobject]@{
        status       = 'failed'
        version      = $Version
        edgeDir      = $src
        installedPath = $target
        sameVolume   = $false
        linked       = @()
        copied       = @()
        missing      = @()
    }

    $volSrc = Get-Wv2VolumeRoot -Path $src
    $volDst = Get-Wv2VolumeRoot -Path $InstallRoot
    $result.sameVolume = ($volSrc -eq $volDst)
    if (-not $result.sameVolume) {
        throw ("跨卷无法建硬链接：Edge 在 {0}，WebView2 在 {1}（需把便携 Edge 挪到同一分区，或用主包完整安装）" -f $volSrc, $volDst)
    }

    # 清掉上次异常退出留下的 staging/.old（不影响识别：版本目录名必须是纯数字）
    foreach ($junk in @(Get-ChildItem -LiteralPath $InstallRoot -Directory -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -like '.staging-*' -or $_.Name -like '.old-*' })) {
        try { Remove-Item -LiteralPath $junk.FullName -Recurse -Force -ErrorAction Stop }
        catch { Write-Wv2Log ("遗留目录删不掉：{0}" -f $junk.FullName) 'warn' }
    }

    $reg = Get-Wv2RegisteredVersion

    # 目录存在 + 版本一致 ≠ 已经是联动：可能只是完整副本（安装器铺的）。
    # 抽查几个"应链接"的文件，硬链接数必须 >= 2，否则视为需要重建。
    # 先看 .linked 标记：有标记且文件齐 → 直接认定已联动，连 fsutil 抽查都省（少起 5 个外部进程）
    $marker = Join-Path $target '.linked'
    $markerOk = (Test-Path -LiteralPath $marker) -and
                (@(Get-ChildItem -LiteralPath $target -Recurse -File -ErrorAction SilentlyContinue).Count -ge @($profile.files).Count)

    $looksLinked = $false
    if (-not $markerOk -and (Test-Path -LiteralPath $target)) {
        $sample = @($profile.files | Where-Object { $_.linkMode -eq 'link' } | Select-Object -First 5)
        $looksLinked = $true
        foreach ($f in $sample) {
            $fp = Join-Path $target $f.target
            if (-not (Test-Path -LiteralPath $fp)) { $looksLinked = $false; break }
            if ((Get-Wv2HardLinkCount -Path $fp) -lt 2) { $looksLinked = $false; break }
        }
    }

    # -SkipRegistry（测试/离线场景）下没有注册表可比，只看文件状态
    $regOk = $false
    if ($SkipRegistry) { $regOk = $true }
    elseif ($reg -and $reg.version -eq $Version) { $regOk = $true }
    if (($markerOk -or $looksLinked) -and $regOk -and -not $Force) {
        Write-Wv2Log ("已是同版本联动目录：{0}" -f $target) 'warn'
        $result.status = 'up-to-date'
        return $result
    }
    if ((Test-Path -LiteralPath $target) -and -not $looksLinked) {
        Write-Wv2Log "同版本目录存在但不是硬链接（完整副本），将重建为联动目录" 'warn'
    }

    # 逐条分类：能链接的、要实拷的、缺的
    $plan = foreach ($f in $profile.files) {
        $srcFile = Join-Path $src ($f.target)
        $hasSrc = Test-Path -LiteralPath $srcFile
        $copySrc = $null
        if ($FallbackDir) {
            $cand = Join-Path $FallbackDir ($f.target)
            if (Test-Path -LiteralPath $cand) { $copySrc = $cand }
        }
        [pscustomobject]@{ rel = $f.target; mode = $f.linkMode; srcFile = $srcFile; hasSrc = $hasSrc; copySrc = $copySrc }
    }

    # 允许把"目标目录自己"当 fallback（安装器场景：文件已铺好，再改成硬链接）。
    # 目标目录随后要被删掉重建，所以先把"必须实拷"的文件挪到临时目录。
    $stagedFromTarget = $null
    $sameAsTarget = ($FallbackDir -and ([IO.Path]::GetFullPath($FallbackDir).TrimEnd('\') -ieq $target.TrimEnd('\')))
    if ($sameAsTarget) {
        $stagedFromTarget = Join-Path $env:TEMP ('wv2stage-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path $stagedFromTarget | Out-Null
        foreach ($f in @($profile.files | Where-Object { $_.linkMode -eq 'copy' })) {
            $sf = Join-Path $target $f.target
            if (-not (Test-Path -LiteralPath $sf)) { continue }
            $dst = Join-Path $stagedFromTarget $f.target
            $dstDir = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
            Copy-Item -LiteralPath $sf -Destination $dst -Force
        }
        Write-Wv2Log '把待实拷的文件先挪到临时目录（fallback 就是目标目录本身）'
        # $plan 是暂存之前算的，copySrc 还指着即将被删的目标目录，这里改指向暂存目录
        foreach ($p in $plan) {
            if ($p.hasSrc) { continue }
            $cand = Join-Path $stagedFromTarget $p.rel
            if (Test-Path -LiteralPath $cand) { $p.copySrc = $cand }
        }
        $FallbackDir = $stagedFromTarget
    }

    try {
        $missing = @($plan | Where-Object { -not $_.hasSrc -and -not $_.copySrc })
        if ($missing.Count -gt 0) {
            $result.missing = @($missing | ForEach-Object { $_.rel })
            $msg = '源目录缺 {0} 个文件且没有 fallback：{1}' -f $missing.Count, (($missing | ForEach-Object { $_.rel }) -join ', ')
            if ($WhatIf) { Write-Wv2Log ('[计划] ' + $msg) 'warn'; return $result }
            throw $msg
        }

        if ($WhatIf) {
            Write-Wv2Log ("[计划] 联动到 {0}：链接 {1} 个、实拷 {2} 个" -f $target,
                @($plan | Where-Object { $_.hasSrc }).Count, @($plan | Where-Object { -not $_.hasSrc }).Count)
            $result.status = 'planned'
            return $result
        }

        # 先在 staging 里建好，再用"两次改名"换上去：
        # 直接删目标目录再重建的话，中间那几秒里任何应用去拿 WebView2 都会报"找不到运行时"
        # （真机上 Clash 就是这样被打断的）。
        $staging = Join-Path $InstallRoot ('.staging-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path $staging | Out-Null
        try {
            foreach ($p in $plan) {
                $dst = Join-Path $staging $p.rel
                $dstDir = Split-Path -Parent $dst
                if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
                if ($p.hasSrc) {
                    New-Wv2HardLink -Link $dst -Target $p.srcFile
                    $result.linked += $p.rel
                } else {
                    Copy-Item -LiteralPath $p.copySrc -Destination $dst -Force
                    $result.copied += $p.rel
                }
            }
            $built = @(Get-ChildItem -LiteralPath $staging -Recurse -File).Count
            if ($built -ne @($profile.files).Count) {
                throw ("staging 文件数不对：期望 {0}，实际 {1}" -f @($profile.files).Count, $built)
            }

            # 换上去：目标改名让位（毫秒级），staging 改名就位
            $oldDir = $null
            if (Test-Path -LiteralPath $target) {
                $oldDir = Join-Path $InstallRoot ('.old-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
                # 必须用 [IO.Directory]::Move：PowerShell 的 Move-Item 改名失败时会退化成
                # "逐个搬子文件"，把目录搬成半截（真机上撞到过 28 个文件变 22 个）。
                try { [System.IO.Directory]::Move($target, $oldDir) }
                catch {
                    # Windows 不允许改名"里面有打开文件的目录"。这时**绝不删目录**——
                    # 删了会让正在用运行时的应用（真机上 Clash 就这样）报"找不到 WebView2"，
                    # 宁可保留完整副本、放弃这次去重。
                    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
                    Write-Wv2Log ("目标目录正被占用，无法原地替换：保留现状（完整副本），本次不去重。原因：{0}" -f $_.Exception.Message) 'warn'
                    # 什么都没换成：别再声称"链接了 26 个"，否则结果 JSON 会骗调用方
                    $result.linked = @()
                    $result.copied = @()
                    # 目录内容没动过、且完整 → 按契约把 pv 指过来（否则调用方拿到 pv 仍旧值）
                    $existing = @(Get-ChildItem -LiteralPath $target -Recurse -File -ErrorAction SilentlyContinue).Count
                    if (-not $SkipRegistry -and $existing -ge @($profile.files).Count) {
                        Write-Wv2ClientRegistry -Version $Version -Location $InstallRoot
                        $result | Add-Member -NotePropertyName pvFlipped -NotePropertyValue $true -Force
                    }
                    $result.status = 'skipped-inuse'
                    return $result
                }
            }
            try { [System.IO.Directory]::Move($staging, $target) }
            catch {
                # 关键不变量：这一步失败时 $target 可能已被挪到 $oldDir，必须挪回来
                $movedBack = $false
                if ($oldDir -and (Test-Path -LiteralPath $oldDir)) {
                    try { [System.IO.Directory]::Move($oldDir, $target); $movedBack = $true } catch { }
                }
                Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
                $result.linked = @()
                $result.copied = @()
                if (-not $movedBack) {
                    throw ("替换版本目录失败，且回滚也失败：请把 {0} 改回 {1} 后重试（原因：{2}）" -f $oldDir, $target, $_.Exception.Message)
                }
                $result.status = 'skipped-inuse'
                Write-Wv2Log ("替换版本目录失败，已回滚为原状：{0}" -f $_.Exception.Message) 'warn'
                return $result
            }
            if ($oldDir) {
                try { [System.IO.Directory]::Delete($oldDir, $true) }
                catch { Write-Wv2Log ("旧目录暂时删不掉，下次再清：{0}" -f $oldDir) 'warn' }
            }
        } finally {
            if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
        }
        # 标记：下次同版本重装时安装器据此跳过铺文件，Link 也据此直接判定"已联动"（不碰目录）
        try {
            $mk = Join-Path $target '.linked'
            [IO.File]::WriteAllText($mk, "linked at " + (Get-Date).ToString('s') + "`r`n")
            # 隐藏+系统：Get-ChildItem 默认不列它，文件计数仍是 28
            (Get-Item -LiteralPath $mk -Force).Attributes = [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System
        } catch { }

        Write-Wv2Log ("联动完成：硬链接 {0} 个、实拷 {1} 个（{2}）" -f $result.linked.Count, $result.copied.Count, $target) 'ok'

        if (-not $SkipRegistry) {
            Write-Wv2ClientRegistry -Version $Version -Location $InstallRoot
        }
        $result.status = 'ok'
        return $result
    } finally {
        if ($stagedFromTarget) { Remove-Item -LiteralPath $stagedFromTarget -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
