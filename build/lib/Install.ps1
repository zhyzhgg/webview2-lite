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

function Get-Wv2InstalledVersions {
    param([string]$InstallRoot)
    if (-not $InstallRoot) { $InstallRoot = (Get-Wv2ApplicationRoot) }
    if (-not (Test-Path -LiteralPath $InstallRoot)) { return @() }
    return @(Get-ChildItem -LiteralPath $InstallRoot -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
             Sort-Object { try { [version]$_.Name } catch { [version]'0.0.0.0' } } -Descending)
}

function Install-Wv2Runtime {
    param(
        [Parameter(Mandatory)][string]$StageDir,
        [Parameter(Mandatory)][string]$Version,
        [string]$InstallRoot,
        [int]$KeepOld = 2,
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
    if ($copied.Count -lt 29) { throw "复制后文件数异常（$($copied.Count) < 29）" }

    Write-Wv2ClientRegistry -Version $Version -Location $InstallRoot

    # 旧版本清理（只留最近 KeepOld 个，含本次）
    $all = Get-Wv2InstalledVersions -InstallRoot $InstallRoot
    $keep = @($all | Select-Object -First ([Math]::Max(1, $KeepOld)))
    foreach ($d in ($all | Where-Object { $keep.Name -notcontains $_.Name })) {
        try {
            if (Test-Wv2VersionInUse -VersionDir $d.FullName) { Write-Wv2Log ("旧版本目录被占用，保留：$($d.Name)") 'warn'; continue }
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
            Write-Wv2Log ("已清理旧版本目录：$($d.Name)") 'ok'
        } catch { Write-Wv2Log ("清理旧版本失败 $($d.Name)：$($_.Exception.Message)") 'warn' }
    }

    $result.status = 'ok'
    return $result
}

function Uninstall-Wv2Runtime {
    param([string]$InstallRoot, [switch]$WhatIf)
    if (-not $InstallRoot) { $InstallRoot = (Get-Wv2ApplicationRoot) }
    $result = New-Wv2Result -Action 'uninstall'
    $reg = Get-Wv2RegisteredVersion
    if ($reg) { $result.previousVersion = $reg.version }

    $dirs = Get-Wv2InstalledVersions -InstallRoot $InstallRoot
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

function Get-Wv2Status {
    $state = Get-Wv2OptimizeState
    $reg = Get-Wv2RegisteredVersion
    $dirs = Get-Wv2InstalledVersions
    $sum = Get-Wv2RunningSummary
    return [pscustomobject]@{
        registered   = $reg
        versions     = @($dirs | ForEach-Object { [pscustomobject]@{ name = $_.Name; bytes = ((Get-ChildItem -LiteralPath $_.FullName -Recurse -File | Measure-Object Length -Sum).Sum) } })
        running      = $sum.items
        runningTotal = $sum.total
        optimize     = $state
        edgeWebViewRoot = (Get-Wv2EdgeWebViewRoot)
    }
}
