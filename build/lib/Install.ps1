#Requires -Version 5.1
<#
  webview2-lite · 安装层
  只负责"把运行时放到位 + 让它被系统认出来"：文件、Clients 注册表、ClientState、卸载项、旧版本清理。
  优化项（服务/任务/策略/ACL）在 Optimize.ps1；运行中检测在 Guard.ps1。
#>

function Write-Wv2ClientRegistry {
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Location,
        [switch]$WhatIf
    )
    $clientPath = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\' + $script:Wv2ClientGuid
    $statePath  = 'SOFTWARE\Microsoft\EdgeUpdate\ClientState\' + $script:Wv2ClientGuid
    $ebPath     = Join-Path $Location $Version

    if ($WhatIf) {
        Write-Wv2Log ("[计划] 写 HKLM(32)\{0}：pv={1} location={2} name={3}" -f $clientPath, $Version, $Location, $script:Wv2ProductFull)
        Write-Wv2Log ("[计划] 写 HKLM(32)\{0}：EBWebView={1} pv={2}" -f $statePath, $ebPath, $Version)
        return
    }

    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
    try {
        $k = $base.CreateSubKey($clientPath)
        try {
            $k.SetValue('pv', $Version, [Microsoft.Win32.RegistryValueKind]::String)
            $k.SetValue('name', $script:Wv2ProductFull, [Microsoft.Win32.RegistryValueKind]::String)
            $k.SetValue('location', $Location, [Microsoft.Win32.RegistryValueKind]::String)
        } finally { $k.Close() }
        $s = $base.CreateSubKey($statePath)
        try {
            $s.SetValue('EBWebView', $ebPath, [Microsoft.Win32.RegistryValueKind]::String)
            $s.SetValue('pv', $Version, [Microsoft.Win32.RegistryValueKind]::String)
            # 清掉历史升级失败痕迹（作者包遗留：InstallerProgress=27 / LastInstallerResult=1 / LastInstallerError=50）
            foreach ($n in 'InstallerProgress', 'LastInstallerResult', 'LastInstallerError', 'LastInstallerExtraCode1', 'LastInstallerResultUIString', 'UpdateAvailableCount', 'UpdateAvailableSince') {
                try { if ($s.GetValue($n, $null) -ne $null) { $s.DeleteValue($n, $false) } } catch { }
            }
        } finally { $s.Close() }
    } finally { $base.Close() }
    Write-Wv2Log ("注册表已写：Clients pv={0}，location={1}" -f $Version, $Location) 'ok'
}

function Remove-Wv2ClientRegistry {
    <#
      .SYNOPSIS
        删掉 Clients/ClientState 里的 WebView2 记录（官方可能写在三个位置，全清）。
    #>
    param([switch]$WhatIf)
    $clientPath = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\' + $script:Wv2ClientGuid
    $statePath  = 'SOFTWARE\Microsoft\EdgeUpdate\ClientState\' + $script:Wv2ClientGuid
    if ($WhatIf) { Write-Wv2Log "[计划] 删除 Clients/ClientState 的 WebView2 键（HKLM 32/64 + HKCU）" ; return }

    foreach ($spec in @(@{ hive = 'LocalMachine'; view = 'Registry32' },
                        @{ hive = 'LocalMachine'; view = 'Registry64' },
                        @{ hive = 'CurrentUser';  view = 'Default' })) {
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                [Microsoft.Win32.RegistryHive]::$($spec.hive), [Microsoft.Win32.RegistryView]::$($spec.view))
            try {
                foreach ($p in $clientPath, $statePath) { try { $base.DeleteSubKeyTree($p, $false) } catch { } }
            } finally { $base.Close() }
        } catch { }
    }
    Write-Wv2Log '已移除 Clients/ClientState 的 WebView2 注册项（HKLM 32/64 + HKCU）' 'ok'
}

function Get-Wv2RegisteredVersion {
    <#
      .SYNOPSIS
        读"已注册的运行时版本"。官方文档给的检测位置是两处：
        HKLM\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226}（按机器装）
        HKCU\Software\Microsoft\EdgeUpdate\Clients\{F3017226}（按用户装）
    #>
    $clientPath = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\' + $script:Wv2ClientGuid

    $k = Open-Wv2RegKey -View '32' -Key $clientPath
    if ($k) {
        try {
            $pv = $k.GetValue('pv', $null)
            $loc = $k.GetValue('location', $null)
            if ($pv) { return [pscustomobject]@{ version = [string]$pv; location = [string]$loc; hive = 'machine' } }
        } finally { $k.Close() }
    }

    # 按用户安装（未提权跑官方安装器时会出现）
    try {
        $hkcu = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Default)
        $ku = $hkcu.OpenSubKey($clientPath)
        if ($ku) {
            try {
                $pv = $ku.GetValue('pv', $null)
                $loc = $ku.GetValue('location', $null)
                if ($pv) { return [pscustomobject]@{ version = [string]$pv; location = [string]$loc; hive = 'user' } }
            } finally { $ku.Close() }
        }
        $hkcu.Close()
    } catch { }
    return $null
}

function Get-Wv2UninstallEntries {
    <#
      .SYNOPSIS
        列出 32/64 两个视图里的卸载项（同一个程序可能只登记在其中一个视图，作者包就登记在 64 位视图）。
    #>
    $out = New-Object System.Collections.ArrayList
    $path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($view in '32', '64') {
        $rv = if ($view -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $rv)
        try {
            $k = $base.OpenSubKey($path)
            if (-not $k) { continue }
            foreach ($n in @($k.GetSubKeyNames())) {
                $sk = $base.OpenSubKey(($path + '\' + $n))
                if (-not $sk) { continue }
                [void]$out.Add([pscustomobject]@{
                    view             = $view
                    key              = $n
                    displayName      = [string]$sk.GetValue('DisplayName', '')
                    displayVersion   = [string]$sk.GetValue('DisplayVersion', '')
                    uninstallString  = [string]$sk.GetValue('UninstallString', '')
                    installLocation  = [string]$sk.GetValue('InstallLocation', '')
                })
                $sk.Close()
            }
            $k.Close()
        } finally { $base.Close() }
    }
    return @($out)
}

function Remove-Wv2UninstallEntry {
    param([Parameter(Mandatory)][string]$View, [Parameter(Mandatory)][string]$Key)
    $path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    $rv = if ($View -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $rv)
    try { $base.DeleteSubKeyTree(($path + '\' + $Key), $false) } finally { $base.Close() }
}

function Remove-Wv2PerUserLeftovers {
    <#
      .SYNOPSIS
        清理"按用户安装"的 WebView2 残留（HKCU 客户端键 + %LOCALAPPDATA%\Microsoft\EdgeWebView）。
      .DESCRIPTION
        按用户的实例优先级高于机器级，不清掉会盖住我们装的那份。作者包也会做这一步。
        返回值是要点：清掉了哪些、哪些因为不存在而跳过。
    #>
    param([switch]$WhatIf)
    $done = New-Object System.Collections.ArrayList
    $clientPath = 'Software\Microsoft\EdgeUpdate\Clients\' + $script:Wv2ClientGuid
    $statePath  = 'Software\Microsoft\EdgeUpdate\ClientState\' + $script:Wv2ClientGuid
    $hive = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Default)
    try {
        foreach ($p in @($clientPath, $statePath)) {
            $exists = $false
            try { $exists = ($null -ne $hive.OpenSubKey($p)) } catch { }
            if (-not $exists) { continue }
            if ($WhatIf) { [void]$done.Add("HKCU\$p（计划删除）"); continue }
            try { $hive.DeleteSubKeyTree($p, $false); [void]$done.Add("HKCU\$p") } catch { Write-Wv2Log ("清理 HKCU\$p 失败：" + $_.Exception.Message) 'warn' }
        }
    } finally { $hive.Close() }

    $perUserDir = Join-Path $env:LOCALAPPDATA 'Microsoft\EdgeWebView'
    if (Test-Path -LiteralPath $perUserDir) {
        if ($WhatIf) { [void]$done.Add("$perUserDir（计划删除）") }
        else {
            try { Remove-Item -LiteralPath $perUserDir -Recurse -Force -ErrorAction Stop; [void]$done.Add($perUserDir) }
            catch { Write-Wv2Log ("清理按用户目录失败：" + $_.Exception.Message) 'warn' }
        }
    }
    if ($done.Count -gt 0) { Write-Wv2Log ('已清理按用户残留：' + ($done -join '；')) 'ok' }
    else { Write-Wv2Log '没有按用户的 WebView2 残留' }
    return @($done)
}

function Set-Wv2LastEdgeRoot {
    <#
      .SYNOPSIS
        只更新 last-options.ini 里的 edgeroot（联动成功后记住，下次自动定位即时可用）。
    #>
    param([Parameter(Mandatory)][string]$EdgeRoot)
    $path = Join-Path $script:Wv2StateDir 'last-options.ini'
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $lines = @(Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction Stop)
        $out = New-Object System.Collections.ArrayList
        $done = $false
        foreach ($line in $lines) {
            if ($line -match '^\s*edgeroot\s*=') { [void]$out.Add('edgeroot=' + $EdgeRoot); $done = $true }
            else { [void]$out.Add($line) }
        }
        if (-not $done) { [void]$out.Add('edgeroot=' + $EdgeRoot) }
        [IO.File]::WriteAllText($path, (($out -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        Write-Wv2Log ("已记住便携 Edge 路径：{0}" -f $EdgeRoot)
    } catch { Write-Wv2Log ("记住 Edge 路径失败：{0}" -f $_.Exception.Message) 'warn' }
}

function Write-Wv2LastOptions {
    <#
      .SYNOPSIS
        记住这次选的优化项，下次安装时预选（作者 Edge-Lite 的做法）。
    #>
    param([string]$Mode, [bool]$Harden, [string]$EdgeCore, [bool]$BlockEdge, [string]$Version, [string]$EdgeRoot)
    $dir = $script:Wv2StateDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $lines = @(
        '[options]'
        ("mode=" + $Mode)
        ("harden=" + $(if ($Harden) { 1 } else { 0 }))
        ("edgecore=" + $EdgeCore)
        ("blockedge=" + $(if ($BlockEdge) { 1 } else { 0 }))
        ("version=" + $Version)
        ("edgeroot=" + $(if ($EdgeRoot) { $EdgeRoot } else { '' }))
        ("savedAt=" + (Get-Date).ToString('o'))
    )
    # UTF-8 无 BOM：ASCIIEncoding 会把中文路径写成 ???；读侧已统一 -Encoding UTF8
    [IO.File]::WriteAllText((Join-Path $dir 'last-options.ini'), (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Wv2InstalledVersions {
    param([string]$InstallRoot)
    if (-not $InstallRoot) { $InstallRoot = (Get-Wv2ApplicationRoot) }
    if (-not (Test-Path -LiteralPath $InstallRoot)) { return @() }
    return @(Get-ChildItem -LiteralPath $InstallRoot -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
             Sort-Object { try { [version]$_.Name } catch { [version]'0.0.0.0' } } -Descending)
}

function Remove-Wv2OldVersions {
    <#
      .SYNOPSIS
        只保留最近 KeepOld 个版本目录（含当前），其余尽力删除。
      .DESCRIPTION
        被进程占用的目录删不掉：Windows 会拒绝，这里跳过并提示，等下次安装再清。
        -AlreadyPlaced（安装器铺文件的路径）也要调用它，否则旧版本会一直留着。
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [int]$KeepOld = 1)
    $all = @(Get-Wv2InstalledVersions -InstallRoot $InstallRoot)
    if ($all.Count -le $KeepOld) { return @() }
    $keep = @($all | Select-Object -First ([Math]::Max(1, $KeepOld)) | ForEach-Object { $_.Name })
    $removed = New-Object System.Collections.ArrayList
    foreach ($d in ($all | Where-Object { $keep -notcontains $_.Name })) {
        if (Test-Wv2VersionInUse -VersionDir $d.FullName) {
            Write-Wv2Log ("旧版本目录正被占用，暂时保留：$($d.Name)（关闭相关程序后，下次安装会清掉）") 'warn'
            continue
        }
        try {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
            [void]$removed.Add($d.Name)
            Write-Wv2Log ("已清理旧版本目录：$($d.Name)") 'ok'
        } catch {
            # 常见两种：文件仍被占用（重启后可删）、或属性/ACL 挡住（清只读 + 夺所有权再试一次）
            Write-Wv2Log ("首次删除失败（$($_.Exception.Message)），清只读/夺所有权后重试…") 'warn'
            # 夺所有权前先查外部硬链：硬链共享 MFT 记录（含属主/ACL），顺着改会污染受保护目录里的同名文件
            $hlsafe = Test-Wv2HardLinkSafe -Path $d.FullName
            if (-not $hlsafe.Safe) {
                Write-Wv2Log ("拒绝夺权重试（{0}）：{1}" -f $hlsafe.Reason, $d.Name) 'warn'
                continue
            }
            try {
                & takeown.exe /f $d.FullName /r /d y *> $null
                & icacls.exe $d.FullName /grant '*S-1-5-32-544:F' /t *> $null
                Get-ChildItem -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue |
                    ForEach-Object { try { $_.Attributes = 'Normal' } catch { } }
                Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
                [void]$removed.Add($d.Name)
                Write-Wv2Log ("重试后已清理旧版本目录：$($d.Name)") 'ok'
            } catch {
                Write-Wv2Log ("旧版本目录仍无法删除：$($d.Name)（多为文件被占用，关闭相关程序或重启后再跑一次）") 'warn'
            }
        }
    }
    return @($removed)
}

function Install-Wv2Runtime {
    param(
        [Parameter(Mandatory)][string]$StageDir,
        [Parameter(Mandatory)][string]$Version,
        [string]$InstallRoot,
        [int]$KeepOld = 1,
        [switch]$Force,
        [switch]$WhatIf
    )
    if (-not $InstallRoot) { $InstallRoot = (Get-Wv2ApplicationRoot) }
    $target = Join-Path $InstallRoot $Version
    $result = New-Wv2Result -Action 'install' -Version $Version
    $result.installedPath = $target
    $result.mode = 'full'

    $reg = Get-Wv2RegisteredVersion
    $result.previousVersion = if ($reg) { $reg.version } else { $null }

    if ((Test-Path -LiteralPath $target)) {
        if ($reg -and $reg.version -eq $Version -and -not $Force) {
            Write-Wv2Log ("已安装同版本 {0}，按「已是最新」处理（需要覆盖请加 -Force）" -f $Version) 'warn'
            $result.status = 'up-to-date'
            return $result
        }
        if (-not $WhatIf) {
            if (Test-Wv2VersionInUse -VersionDir $target) {
                throw "目标版本目录正被使用（$target）：请先关闭正在使用 WebView2 的程序，或换装新版本目录。"
            }
            Write-Wv2Log ("覆盖已存在的版本目录：$target") 'warn'
            Remove-Item -LiteralPath $target -Recurse -Force
        }
    }

    if ($WhatIf) {
        Write-Wv2Log ("[计划] 复制 {0} → {1}" -f $StageDir, $target)
        Write-Wv2ClientRegistry -Version $Version -Location $InstallRoot -WhatIf
        return $result
    }

    New-Item -ItemType Directory -Force -Path $target | Out-Null
    Copy-Item -Path (Join-Path $StageDir '*') -Destination $target -Recurse -Force
    $copied = @(Get-ChildItem -LiteralPath $target -Recurse -File)
    $bytes = ($copied | Measure-Object Length -Sum).Sum
    Write-Wv2Log ("已复制 {0} 个文件 / {1} → {2}" -f $copied.Count, (Format-Wv2Size $bytes), $target) 'ok'
    $expect = @(Get-ChildItem -LiteralPath $StageDir -Recurse -File).Count
    if ($copied.Count -lt $expect) { throw "复制后文件数异常（$($copied.Count) < 源 $expect）" }

    Write-Wv2ClientRegistry -Version $Version -Location $InstallRoot

    # 旧版本清理（只留最近 KeepOld 个，含本次）
    $removed = @(Remove-Wv2OldVersions -InstallRoot $InstallRoot -KeepOld $KeepOld)
    $result.removedVersions = @($removed)

    $result.status = 'ok'
    return $result
}

function Uninstall-Wv2Runtime {
    param([string]$InstallRoot, [switch]$WhatIf, [switch]$SkipRegistry)
    if (-not $InstallRoot) { $InstallRoot = (Get-Wv2ApplicationRoot) }
    $result = New-Wv2Result -Action 'uninstall'
    $reg = Get-Wv2RegisteredVersion
    if ($reg) { $result.previousVersion = $reg.version }

    $dirs = @(Get-Wv2InstalledVersions -InstallRoot $InstallRoot)
    if ($dirs.Count -eq 0 -and -not $reg) {
        Write-Wv2Log '没有发现已安装的 WebView2 运行时' 'warn'
        $result.status = 'up-to-date'
        return $result
    }
    $failedDirs = New-Object System.Collections.ArrayList
    $removedDirs = New-Object System.Collections.ArrayList
    foreach ($d in $dirs) {
        if (-not $WhatIf -and (Test-Wv2VersionInUse -VersionDir $d.FullName)) {
            Write-Wv2Log ("目录正被使用，跳过：$($d.FullName)") 'warn'
            [void]$failedDirs.Add($d.FullName)
            continue
        }
        if ($WhatIf) { Write-Wv2Log ("[计划] 删除 {0}" -f $d.FullName) ; continue }
        try {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
            [void]$removedDirs.Add($d.FullName)
            Write-Wv2Log ("已删除 {0}" -f $d.FullName) 'ok'
        } catch {
            Write-Wv2Log ("删除失败：{0}（{1}）" -f $d.FullName, $_.Exception.Message) 'warn'
            [void]$failedDirs.Add($d.FullName)
        }
    }
    if (-not $WhatIf -and -not $SkipRegistry) {
        # 卸载只删运行时版本目录；{app} 下的脚本与目录交给安装器自己的文件清单
        Remove-Wv2ClientRegistry -WhatIf:$WhatIf
    }
    $result | Add-Member -NotePropertyName removedDirs -NotePropertyValue @($removedDirs) -Force
    $result | Add-Member -NotePropertyName failedDirs  -NotePropertyValue @($failedDirs) -Force
    if (@($failedDirs).Count -gt 0) {
        # 关键：不能报 ok —— 安装器靠这个状态决定是否中止卸载（否则就是"假成功"）
        $result.status = 'partial'
        $result.errors = @(@($failedDirs) | ForEach-Object { '未能删除：' + $_ })
    } else {
        $result.status = 'ok'
    }
    return $result
}

function Invoke-Wv2PurgeOfficial {
    <#
      .SYNOPSIS
        把机器上的"官方" WebView2 运行时清掉（首次安装前用）。
      .DESCRIPTION
        做法参照官方文档与社区实现（Diraw/AI-Screenshot-Translator、Atlas-OS/Atlas、padsalatushal/Edge-Removal）：
        - 官方安装位置有两处：ProgramFiles(x86)（按机器装）与 %LOCALAPPDATA%（按用户装，未提权时会出现）
        - 卸载命令是 <Application>\<ver>\Installer\setup.exe 加上 --uninstall [--msedgewebview2|--msedgewebview]
          --system-level --verbose-logging --force-uninstall；两个产品名写法现实中都在用，逐个试
        - 成功码要接受 3010（需要重启）；卸载完再复查注册表，没清掉就手动补
        - --force-uninstall 会走 Restart Manager，可能把正在用的程序关掉甚至注销用户（Atlas 的注释里专门强调），
          所以有程序在用时默认不干，除非 -Force
      .OUTPUTS
        status = absent | purged | skipped-self | skipped-inuse | failed
    #>
    param([string]$InstallRoot, [switch]$Force, [switch]$SkipRegistry, [switch]$WhatIf)
    # @() 是定长数组，.Add() 会抛 "Collection was of a fixed size"（PS 5.1 同样）→ 用 ArrayList 收集
    $entriesOut = New-Object System.Collections.ArrayList
    $dirsOut = New-Object System.Collections.ArrayList
    $errsOut = New-Object System.Collections.ArrayList
    $result = [pscustomobject]@{
        status         = 'absent'
        method         = ''
        removedEntries = @()
        removedDirs    = @()
        errors         = @()
    }
    $ours = '{A1C7F3B2-5E4D-4A8B-9C1E-0F2D3B4A5C6D}_is1'
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $localApp = [Environment]::GetEnvironmentVariable('LOCALAPPDATA')
    $roots = @()
    if ($InstallRoot) { $roots += $InstallRoot }
    else {
        if ($pf86) { $roots += (Join-Path $pf86 'Microsoft\EdgeWebView\Application') }
        if ($localApp) { $roots += (Join-Path $localApp 'Microsoft\EdgeWebView\Application') }
    }
    $roots = @($roots | Where-Object { $_ } | Select-Object -Unique)

    # 自我保护：本机已经是我们装的（有条目或上次选项）就什么都不做
    $entries = @(Get-Wv2UninstallEntries)
    $hasSelf = @($entries | Where-Object { $_.key -eq $ours }).Count -gt 0
    $lastOpt = Join-Path $script:Wv2StateDir 'last-options.ini'
    if ((-not $Force) -and ($hasSelf -or (Test-Path -LiteralPath $lastOpt))) {
        Write-Wv2Log '本机已有 webview2-lite 安装，跳过"清理官方运行时"'
        $result.status = 'skipped-self'
        return $result
    }

    $reg = Get-Wv2RegisteredVersion
    $official = @($entries | Where-Object { $_.key -ne $ours -and $_.displayName -match 'Microsoft Edge WebView2 Runtime' })
    $dirs = @()
    foreach ($r in $roots) {
        foreach ($d in @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue)) { $dirs += $d }
    }

    if (-not $reg -and $official.Count -eq 0 -and $dirs.Count -eq 0) {
        Write-Wv2Log '没有发现官方 WebView2 运行时，无需清理'
        return $result
    }

    # 官方卸载器：先按已知版本拼路径，再退到递归找 setup.exe
    $setupExe = $null
    $verList = @()
    if ($reg -and -not $InstallRoot) { $verList += [string]$reg.version }
    foreach ($d in $dirs) { $verList += $d.Name }
    foreach ($v in ($verList | Select-Object -Unique)) {
        foreach ($r in $roots) {
            $cand = Join-Path (Join-Path (Join-Path $r $v) 'Installer') 'setup.exe'
            if (Test-Path -LiteralPath $cand) { $setupExe = $cand; break }
        }
        if ($setupExe) { break }
    }
    if (-not $setupExe) {
        foreach ($r in $roots) {
            $cand = Get-ChildItem -LiteralPath $r -Filter 'setup.exe' -Recurse -Depth 3 -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($cand) { $setupExe = $cand.FullName; break }
        }
    }

    # 有程序正在用运行时 → --force-uninstall 可能走 Restart Manager 把人踢下线，默认不干
    $sum = Get-Wv2RunningSummary
    if ($sum.total -gt 0 -and -not $Force) {
        Write-Wv2Log ("有 {0} 个 WebView2 进程在运行，跳过官方清理（官方卸载器可能强制关闭/注销）；如确需清理请加 -Force" -f $sum.total) 'warn'
        $result.status = 'skipped-inuse'
        return $result
    }

    # 1) 走官方卸载器：两种产品名写法 × 是否 system-level，逐个试
    if ($setupExe) {
        Write-Wv2Log ("发现官方卸载器：{0}" -f $setupExe)
        $elevated = Test-Wv2Admin
        $variants = New-Object System.Collections.ArrayList
        foreach ($name in '--msedgewebview2', '--msedgewebview', '') {
            $base = @('--uninstall')
            if ($name) { $base += $name }
            if ($elevated) { [void]$variants.Add(@($base + @('--system-level', '--verbose-logging', '--force-uninstall'))) }
            [void]$variants.Add(@($base + @('--verbose-logging', '--force-uninstall')))
        }

        if ($WhatIf) {
            Write-Wv2Log ("[计划] 官方卸载器依次尝试：{0}" -f (($variants[0]) -join ' '))
            $result.status = 'purged'
            $result.method = 'official-uninstaller'
            return $result
        }

        foreach ($args in $variants) {
            try {
                Write-Wv2Log ("调用官方卸载器：{0}" -f ($args -join ' '))
                $proc = Start-Process -FilePath $setupExe -ArgumentList $args -Wait -PassThru -WindowStyle Hidden
                Write-Wv2Log ("退出码：{0}" -f $proc.ExitCode)
                # 0 = 成功；3010 = 成功但需要重启
                if ($proc.ExitCode -in 0, 3010) { break }
            } catch {
                Write-Wv2Log ("调用失败：{0}" -f $_.Exception.Message) 'warn'
                [void]$errsOut.Add($_.Exception.Message)
            }
        }

        # 复查：注册表里还有没有
        $still = Get-Wv2RegisteredVersion
        $leftDirs = @()
        foreach ($r in $roots) { $leftDirs += @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue) }
        if (-not $still -and $leftDirs.Count -eq 0) {
            $result.status = 'purged'
            $result.method = 'official-uninstaller'
            $result.removedEntries = @($official | ForEach-Object { $_.key })
            Write-Wv2Log '官方运行时已由官方卸载器移除' 'ok'
            return $result
        }
        Write-Wv2Log ("官方卸载器之后仍残留：注册表={0}，目录 {1} 个 → 转手动清理" -f [bool]$still, $leftDirs.Count) 'warn'
    }

    # 2) 手动清理
    $result.method = 'manual'
    foreach ($e in $official) {
        if ($SkipRegistry) { Write-Wv2Log ("跳过注册表改动（-SkipRegistry）：{0}" -f $e.key) ; continue }
        if ($WhatIf) { Write-Wv2Log ("[计划] 删除官方卸载条目：{0}（视图 {1}）" -f $e.displayName, $e.view) ; continue }
        try { Remove-Wv2UninstallEntry -View $e.view -Key $e.key; Write-Wv2Log ("已删除卸载条目：{0}" -f $e.key) 'ok'; [void]$entriesOut.Add($e.key) }
        catch { Write-Wv2Log ("删卸载条目失败：{0}" -f $_.Exception.Message) 'warn'; [void]$errsOut.Add($_.Exception.Message) }
    }
    $anyInUse = $false
    foreach ($d in $dirs) {
        if ($WhatIf) { Write-Wv2Log ("[计划] 删除版本目录：{0}" -f $d.FullName) ; continue }
        if (Test-Wv2VersionInUse -VersionDir $d.FullName) {
            $anyInUse = $true
            Write-Wv2Log ("目录正被使用，保留：{0}" -f $d.FullName) 'warn'
            continue
        }
        try {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
            Write-Wv2Log ("已删除版本目录：{0}" -f $d.Name) 'ok'
            [void]$dirsOut.Add($d.Name)
        } catch {
            # 只读/权限：清属性、夺所有权后再试一次（先查外部硬链，别顺着硬链改系统组件权限）
            $hlsafe2 = Test-Wv2HardLinkSafe -Path $d.FullName
            if (-not $hlsafe2.Safe) {
                Write-Wv2Log ("拒绝夺权重试（{0}）：{1}" -f $hlsafe2.Reason, $d.Name) 'warn'
                [void]$errsOut.Add($hlsafe2.Reason)
                continue
            }
            try {
                Get-ChildItem -LiteralPath $d.FullName -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Attributes = 'Normal' }
                & takeown.exe /F $d.FullName /R /D Y *> $null
                & icacls.exe $d.FullName /grant '*S-1-5-32-544:(OI)(CI)F' /T /C *> $null
                Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
                Write-Wv2Log ("已删除版本目录（重试成功）：{0}" -f $d.Name) 'ok'
                [void]$dirsOut.Add($d.Name)
            } catch {
                Write-Wv2Log ("删除版本目录失败：{0}（{1}）" -f $d.Name, $_.Exception.Message) 'warn'
                [void]$errsOut.Add($_.Exception.Message)
            }
        }
    }

    if (-not $WhatIf -and -not $SkipRegistry) {
        # 三个位置（HKLM 32/64 视图 + HKCU）的 Clients/ClientState 一起清，随后由我们写自己的
        try { Remove-Wv2ClientRegistry } catch { }
    }

    $result.removedEntries = @($entriesOut)
    $result.removedDirs = @($dirsOut)
    $result.errors = @($errsOut)

    if ($anyInUse) { $result.status = 'skipped-inuse' }
    elseif (@($errsOut).Count -gt 0 -and @($dirsOut).Count -eq 0 -and @($entriesOut).Count -eq 0) { $result.status = 'failed' }
    else { $result.status = 'purged' }
    Write-Wv2Log ("官方运行时清理结果：{0}（方式 {1}）" -f $result.status, $result.method) $(if ($result.status -eq 'purged') { 'ok' } else { 'warn' })
    return $result
}

function Get-Wv2Status {
    $state = Get-Wv2OptimizeState
    $reg = Get-Wv2RegisteredVersion
    $dirs = @(Get-Wv2InstalledVersions)
    $sum = Get-Wv2RunningSummary
    return [pscustomobject]@{
        registered   = $reg
        versions     = @($dirs | ForEach-Object {
                            # 不要复用 $sum：外面那个 $sum 是运行汇总，循环里改名避免遮蔽
                            $fileBytes = (Get-ChildItem -LiteralPath $_.FullName -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
                            if ($null -eq $fileBytes) { $fileBytes = 0 }
                            [pscustomobject]@{ name = $_.Name; bytes = [long]$fileBytes }
                        })
        running      = $sum.items
        runningTotal = $sum.total
        optimize     = $state
        edgeWebViewRoot = (Get-Wv2EdgeWebViewRoot)
    }
}

function Get-Wv2HostCacheRoots {
    <#
      .SYNOPSIS
        列出各宿主程序的 EBWebView 根目录（只读探测）。
      .DESCRIPTION
        典型布局：%LOCALAPPDATA%\<宿主程序>\EBWebView\{Default\Cache,...}
        UWP/打包应用另有 %LOCALAPPDATA%\Packages\<包族名>\LocalCache\...，一并纳入。
      .PARAMETER LocalAppData
        仅供测试注入（默认 $env:LOCALAPPDATA）。
    #>
    param([string]$LocalAppData)
    if (-not $LocalAppData) { $LocalAppData = $env:LOCALAPPDATA }
    $out = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($LocalAppData) -or -not (Test-Path -LiteralPath $LocalAppData)) { return @() }
    foreach ($d in @(Get-ChildItem -LiteralPath $LocalAppData -Directory -Force -ErrorAction SilentlyContinue)) {
        $eb = Join-Path $d.FullName 'EBWebView'
        if (Test-Path -LiteralPath $eb) { [void]$out.Add([pscustomobject]@{ host = $d.Name; root = $eb }) }
    }
    $pkgs = Join-Path $LocalAppData 'Packages'
    if (Test-Path -LiteralPath $pkgs) {
        foreach ($d in @(Get-ChildItem -LiteralPath $pkgs -Directory -Force -ErrorAction SilentlyContinue)) {
            $eb = Join-Path $d.FullName 'LocalCache\EBWebView'
            if (Test-Path -LiteralPath $eb) { [void]$out.Add([pscustomobject]@{ host = $d.Name; root = $eb }) }
        }
    }
    return @($out)
}

function Get-Wv2HostCacheTargets {
    <#
      .SYNOPSIS
        白名单：相对 EBWebView 根的**可再生缓存**子目录。
      .DESCRIPTION
        红线（2026-12-04 定）：绝不整目录删 EBWebView —— 登录态/Cookie/本地数据库都在
        Default\ 下的 Cookies、Login Data、Web Data、Local Storage、IndexedDB、Network 等处。
        这里只允许逐条列出的纯缓存目录；不在名单里的路径一律不碰，也不做通配。
    #>
    return @(
        'Default\Cache'
        'Default\Code Cache'
        'Default\GPUCache'
        'Default\DawnCache'
        'Default\DawnGraphiteCache'
        'Default\DawnWebGPUCache'
        'Default\GrShaderCache'
        'Default\ShaderCache'
        'Default\Service Worker\ScriptCache'
        # 刻意**不**包含：blob_storage（IndexedDB 引用的 blob 可能在此）、
        # Service Worker\CacheStorage（离线应用数据）、Network（Cookies/网络状态全在这）
        'GPUCache'
        'ShaderCache'
        'GrShaderCache'
    )
}

function Clear-Wv2HostCaches {
    <#
      .SYNOPSIS
        只清各宿主程序的 WebView2 可再生缓存（默认不参与卸载，由用户显式勾选）。
      .OUTPUTS
        hosts（每项：host/root/freedBytes/removed/skipped）、freedBytes、removedCount
    #>
    param([string]$LocalAppData, [switch]$WhatIf)
    $targets = @(Get-Wv2HostCacheTargets)
    $hosts = New-Object System.Collections.ArrayList
    $totalBytes = [long]0
    $removedCount = 0
    foreach ($h in @(Get-Wv2HostCacheRoots -LocalAppData $LocalAppData)) {
        $freed = [long]0
        $removed = New-Object System.Collections.ArrayList
        $skipped = New-Object System.Collections.ArrayList
        foreach ($rel in $targets) {
            $path = Join-Path $h.root $rel
            if (-not (Test-Path -LiteralPath $path)) { continue }
            # 双保险：路径必须仍在该宿主 EBWebView 根之下（防拼接出界）
            $full = [IO.Path]::GetFullPath($path)
            $base = [IO.Path]::GetFullPath($h.root).TrimEnd('\') + '\'
            if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $bytes = [long]0
            try { $bytes = [long]((Get-ChildItem -LiteralPath $full -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum) } catch { }
            if ($WhatIf) { [void]$removed.Add($rel); $freed += $bytes; continue }
            try {
                Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop
                [void]$removed.Add($rel)
                $freed += $bytes
            } catch {
                # 宿主正在运行时会失败：这是正常情况，跳过即可，不是错误
                [void]$skipped.Add($rel + '（' + $_.Exception.Message + '）')
            }
        }
        if ($removed.Count -gt 0 -or $skipped.Count -gt 0) {
            [void]$hosts.Add([pscustomobject]@{
                host       = $h.host
                root       = $h.root
                freedBytes = $freed
                removed    = @($removed)
                skipped    = @($skipped)
            })
            $totalBytes += $freed
            $removedCount += $removed.Count
        }
    }
    if (-not $WhatIf) {
        if ($removedCount -gt 0) { Write-Wv2Log ("已清理 {0} 个宿主缓存目录，释放 {1}" -f $removedCount, (Format-Wv2Size $totalBytes)) 'ok' }
        else { Write-Wv2Log '没有可清理的宿主缓存（或宿主正在运行）' }
    } else {
        Write-Wv2Log ("[计划] 可清理 {0} 个宿主缓存目录，约 {1}" -f $removedCount, (Format-Wv2Size $totalBytes))
    }
    return [pscustomobject]@{ hosts = @($hosts); freedBytes = $totalBytes; removedCount = $removedCount }
}
