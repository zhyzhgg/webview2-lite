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
    param([switch]$WhatIf)
    $clientPath = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\' + $script:Wv2ClientGuid
    $statePath  = 'SOFTWARE\Microsoft\EdgeUpdate\ClientState\' + $script:Wv2ClientGuid
    if ($WhatIf) { Write-Wv2Log "[计划] 删除 Clients/ClientState 的 WebView2 键" ; return }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
    try {
        foreach ($p in $clientPath, $statePath) {
            try { $base.DeleteSubKeyTree($p, $false) } catch { }
        }
    } finally { $base.Close() }
    Write-Wv2Log '已移除 Clients/ClientState 的 WebView2 注册项' 'ok'
}

function Get-Wv2RegisteredVersion {
    $clientPath = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\' + $script:Wv2ClientGuid
    $k = Open-Wv2RegKey -View '32' -Key $clientPath
    if (-not $k) { return $null }
    try {
        $pv = $k.GetValue('pv', $null)
        $loc = $k.GetValue('location', $null)
        if (-not $pv) { return $null }
        return [pscustomobject]@{ version = [string]$pv; location = [string]$loc }
    } finally { $k.Close() }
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
        $lines = @(Get-Content -LiteralPath $path -ErrorAction Stop)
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
    [IO.File]::WriteAllText((Join-Path $dir 'last-options.ini'), (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.ASCIIEncoding))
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
    $result | Add-Member -NotePropertyName removedVersions -NotePropertyValue @($removed) -Force

    $result.status = 'ok'
    return $result
}

function Uninstall-Wv2Runtime {
    param([string]$InstallRoot, [switch]$WhatIf)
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
    foreach ($d in $dirs) {
        if (-not $WhatIf -and (Test-Wv2VersionInUse -VersionDir $d.FullName)) {
            Write-Wv2Log ("目录正被使用，跳过：$($d.FullName)") 'warn'
            continue
        }
        if ($WhatIf) { Write-Wv2Log ("[计划] 删除 {0}" -f $d.FullName) ; continue }
        Remove-Item -LiteralPath $d.FullName -Recurse -Force
        Write-Wv2Log ("已删除 {0}" -f $d.FullName) 'ok'
    }
    Remove-Wv2ClientRegistry -WhatIf:$WhatIf
    $result.status = 'ok'
    return $result
}

function Invoke-Wv2PurgeOfficial {
    <#
      .SYNOPSIS
        把机器上"官方"的 WebView2 运行时清掉（首次安装前用）。
      .DESCRIPTION
        官方卸载方式是 <安装目录>\Application\<ver>\Installer\setup.exe
        --uninstall --msedgewebview2 --system-level --verbose-logging --force-uninstall。
        有卸载器就调它；没有（或失败）就退到手动清理：删卸载条目 + 删版本目录 + 清 Clients/ClientState。
        绝不整目录删 Application（我们的硬链接可能在旁边），也绝不因为失败阻断安装。
      .OUTPUTS
        status = absent | purged | skipped-self | skipped-inuse | failed
    #>
    param([string]$InstallRoot, [switch]$Force, [switch]$WhatIf)
    $result = [pscustomobject]@{
        status         = 'absent'
        method         = ''
        removedEntries = @()
        removedDirs    = @()
        errors         = @()
    }
    $appRoot = if ($InstallRoot) { $InstallRoot } else { Get-Wv2ApplicationRoot }
    $ours = '{A1C7F3B2-5E4D-4A8B-9C1E-0F2D3B4A5C6D}_is1'

    # 自我保护：本机已经是我们装的（有条目或上次选项）就什么都不做
    $entries = @(Get-Wv2UninstallEntries)
    $hasSelf = @($entries | Where-Object { $_.key -eq $ours }).Count -gt 0
    $lastOpt = Join-Path $script:Wv2StateDir 'last-options.ini'
    if ((-not $Force) -and ($hasSelf -or (Test-Path -LiteralPath $lastOpt))) {
        Write-Wv2Log '本机已有 webview2-lite 安装，跳过"清理官方运行时"'
        $result.status = 'skipped-self'
        return $result
    }

    $dirs = @(Get-ChildItem -LiteralPath $appRoot -Directory -ErrorAction SilentlyContinue)
    $official = @($entries | Where-Object { $_.key -ne $ours -and $_.displayName -match 'Microsoft Edge WebView2 Runtime' })

    # 官方卸载器：优先找目录里的 Installer\setup.exe，其次看卸载条目里写的路径
    $setupExe = $null
    foreach ($d in $dirs) {
        $cand = Join-Path (Join-Path $d.FullName 'Installer') 'setup.exe'
        if (Test-Path -LiteralPath $cand) { $setupExe = $cand; break }
    }
    if (-not $setupExe) {
        foreach ($e in $official) {
            if ($e.uninstallString -match '"([^"]*setup\.exe)"') {
                if (Test-Path -LiteralPath $matches[1]) { $setupExe = $matches[1]; break }
            }
        }
    }

    if ($official.Count -eq 0 -and -not $setupExe -and $dirs.Count -eq 0) {
        Write-Wv2Log '没有发现官方 WebView2 运行时，无需清理'
        return $result
    }

    # 1) 走官方卸载器
    if ($setupExe) {
        Write-Wv2Log ("发现官方卸载器：{0}" -f $setupExe)
        if ($WhatIf) {
            Write-Wv2Log ("[计划] setup.exe --uninstall --msedgewebview2 --system-level --force-uninstall")
            $result.status = 'purged'
            $result.method = 'official-uninstaller'
            return $result
        }
        try {
            $args = @('--uninstall', '--msedgewebview2', '--system-level', '--verbose-logging', '--force-uninstall')
            $proc = Start-Process -FilePath $setupExe -ArgumentList $args -Wait -PassThru -WindowStyle Hidden
            Write-Wv2Log ("官方卸载器退出码：{0}" -f $proc.ExitCode)
        } catch {
            Write-Wv2Log ("调用官方卸载器失败：{0}" -f $_.Exception.Message) 'warn'
            [void]$result.errors.Add($_.Exception.Message)
        }
        $leftDirs = @(Get-ChildItem -LiteralPath $appRoot -Directory -ErrorAction SilentlyContinue)
        if ($leftDirs.Count -eq 0) {
            $result.status = 'purged'
            $result.method = 'official-uninstaller'
            $result.removedEntries = @($official | ForEach-Object { $_.key })
            Write-Wv2Log '官方运行时已由官方卸载器移除' 'ok'
            return $result
        }
        Write-Wv2Log ("官方卸载器之后仍有 {0} 个版本目录，转为手动清理" -f $leftDirs.Count) 'warn'
    }

    # 2) 手动清理
    $result.method = 'manual'
    foreach ($e in $official) {
        if ($WhatIf) { Write-Wv2Log ("[计划] 删除官方卸载条目：{0}（视图 {1}）" -f $e.displayName, $e.view) ; continue }
        try { Remove-Wv2UninstallEntry -View $e.view -Key $e.key; Write-Wv2Log ("已删除卸载条目：{0}" -f $e.key) 'ok'; [void]$result.removedEntries.Add($e.key) }
        catch { Write-Wv2Log ("删卸载条目失败：{0}" -f $_.Exception.Message) 'warn'; [void]$result.errors.Add($_.Exception.Message) }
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
            [void]$result.removedDirs.Add($d.Name)
        } catch {
            # 常见于只读/权限：清掉只读属性、夺回所有权再试一次
            try {
                Get-ChildItem -LiteralPath $d.FullName -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Attributes = 'Normal' }
                & takeown.exe /F $d.FullName /R /D Y *> $null
                & icacls.exe $d.FullName /grant "*S-1-5-32-544:(OI)(CI)F" /T /C *> $null
                Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
                Write-Wv2Log ("已删除版本目录（重试成功）：{0}" -f $d.Name) 'ok'
                [void]$result.removedDirs.Add($d.Name)
            } catch {
                Write-Wv2Log ("删除版本目录失败：{0}（{1}）" -f $d.Name, $_.Exception.Message) 'warn'
                [void]$result.errors.Add($_.Exception.Message)
            }
        }
    }

    if (-not $WhatIf) {
        # 官方那套安装记录（pv/location）也一并清掉，随后由我们写入自己的
        try { Remove-Wv2ClientRegistry } catch { }
    }

    if ($anyInUse) { $result.status = 'skipped-inuse' }
    elseif ($result.errors.Count -gt 0 -and @($result.removedDirs).Count -eq 0 -and @($result.removedEntries).Count -eq 0) { $result.status = 'failed' }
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
