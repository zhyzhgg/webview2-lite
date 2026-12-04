#Requires -Version 5.1
<#
.SYNOPSIS
    webview2-lite 运行时命令行（安装器与 Edge 便携面板共用入口）。

.DESCRIPTION
    安装器 / 面板 / 手工都调这一个脚本：
      Status    本机状态（已注册版本、已装版本、运行中程序、封堵状态）
      Probe     只探测运行中的 WebView2 程序（安装器用来决定是否拦住）
      Install   安装或更新运行时（复制/注册/优化/清理旧版本）
      Uninstall 卸载
      Optimize  只执行优化项（封堵）
      Restore   按 undo 记录还原优化项
      CleanCaches 只清各宿主程序的 WebView2 可再生缓存（不动登录态）

    结果统一写到 -Result 指定的 JSON（schemaVersion=1），面板只读它，不解析控制台输出。

.PARAMETER Close
    允许关闭正在使用运行时的程序（优雅关闭；配合 -ForceClose 才强制结束）。

.PARAMETER AllowRunning
    只对"装新版本目录"放行：老版本的进程继续跑旧运行时，新会话用新版本。

.PARAMETER AlreadyPlaced
    文件已由安装器铺好（Inno 的 [Files] 段），这里只做注册表/优化/清理。
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Probe', 'Install', 'Uninstall', 'Optimize', 'Restore', 'Link', 'Clean', 'CleanCaches', 'Tidy', 'Purge', 'Inbox')]
    [string]$Action = 'Status',

    [string]$Version,
    [string]$StageDir,
    [string]$InstallRoot,
    [string]$LibDir,
    [string]$Result,
    [string]$UndoPath,
    [string]$SimpleOut,

    [ValidateSet('delete', 'disable', 'keep', 'none')][string]$Optimize = 'delete',
    [ValidateSet('auto', 'skip')][string]$EdgeCore = 'auto',
    [switch]$BlockEdge,
    [switch]$Harden,
    [switch]$NoProgramData,
    [switch]$SkipOptimize,

    [string]$EdgeRoot,
    [string]$FallbackDir,
    [string]$PayloadZip,
    [string]$Link = 'off',
    [switch]$KeepBlocking,
    [switch]$CleanHostCache,
    [switch]$PurgeOfficial,
    [switch]$SkipRegistry,
    [switch]$AlreadyPlaced,
    [switch]$Close,
    [switch]$ForceClose,
    [switch]$AllowRunning,
    [int]$KeepOld = 1,
    [switch]$Force,
    [switch]$WhatIf,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

# lib 定位：仓库内 build\lib；安装后 {app}\litesetup\lib
$candidates = @()
if ($LibDir) {
    # 安装器在 ssInstall 阶段把脚本解到 {tmp}：可能平铺，也可能在 {tmp}\lib
    $candidates += $LibDir
    $candidates += (Join-Path $LibDir 'lib')
}
$candidates += @(
    (Join-Path $PSScriptRoot 'lib'),
    (Join-Path (Split-Path -Parent $PSScriptRoot) 'build\lib'),
    (Join-Path $PSScriptRoot '..\build\lib')
)
$libDir = $null
foreach ($c in $candidates) {
    if (Test-Path -LiteralPath (Join-Path $c 'Common.ps1')) { $libDir = (Resolve-Path -LiteralPath $c).Path; break }
}
if (-not $libDir) { throw "找不到 lib 目录（查找过：$($candidates -join '; ')）" }

. (Join-Path $libDir 'Common.ps1')
. (Join-Path $libDir 'Payload.ps1')
. (Join-Path $libDir 'Guard.ps1')
. (Join-Path $libDir 'Optimize.ps1')
. (Join-Path $libDir 'Install.ps1')
. (Join-Path $libDir 'Link.ps1')
. (Join-Path $libDir 'Inbox.ps1')

$script:Wv2Quiet = [bool]$Quiet
$logPath = Join-Path $script:Wv2StateDir ('logs\wv2lite-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
Initialize-Wv2Log -Path $logPath

function Has-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $false }
    return [bool]($Object.PSObject.Properties[$Name])
}

function Write-SimpleOut {
    param([string]$Path, [hashtable]$Pairs)
    if (-not $Path) { return }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('[result]')
    foreach ($k in ($Pairs.Keys | Sort-Object)) {
        $v = $Pairs[$k]
        if ($null -eq $v) { $v = '' }
        $lines.Add("$k=$v")
    }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [IO.File]::WriteAllText($Path, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
}
function Write-ResultAndExit {
    param($ResultObject, [int]$Code)
    if ($SimpleOut -and -not (Test-Path -LiteralPath $SimpleOut)) {
        $reason = ''
        if ($ResultObject.PSObject.Properties['reason']) { $reason = [string]$ResultObject.reason }
        Write-SimpleOut -Path $SimpleOut -Pairs @{
            status  = [string]$ResultObject.status
            code    = $Code
            reason  = $reason
            version = [string]$ResultObject.version
            errors  = (($ResultObject.errors | Where-Object { $_ }) -join ' | ')
        }
    }
    # 收尾（logPath/finishedAt/写 JSON）统一走 Complete-Wv2Result，别在两处维护同一套
    [void](Complete-Wv2Result -Result $ResultObject -ResultPath $Result -ExitCode $Code)
    exit $Code
}

function New-UndoPath {
    $dir = Join-Path $script:Wv2StateDir 'undo'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    return (Join-Path $dir ('undo-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json'))
}

try {
    switch ($Action) {

        'Status' {
            $st = Get-Wv2Status
            Write-Wv2Log ("已注册版本：{0}（location={1}）" -f $(if ($st.registered) { $st.registered.version } else { '<无>' }), $(if ($st.registered) { $st.registered.location } else { '-' })) 'step'
            Write-Wv2Log ("已装版本目录：{0}" -f (($st.versions | ForEach-Object { '{0}({1})' -f $_.name, (Format-Wv2Size $_.bytes) }) -join ', '))
            Write-Wv2Log ("运行中 WebView2 进程：{0}" -f $st.runningTotal)
            foreach ($r in $st.running) { Write-Wv2Log ("  - {0} × {1}" -f $r.host, $r.count) }
            # 分三组报，别把"没做"和"没法判定"混成一个数字
            Write-Wv2Log ("WebView2 冻结（主目标）：{0}" -f $(if ($st.optimize.optimized) { '达标' } else { '待办 ' + $st.optimize.pending.Count + ' 条' })) $(if ($st.optimize.optimized) { 'ok' } else { 'warn' })
            foreach ($p in $st.optimize.pending) { Write-Wv2Log ("  ! " + $p) 'warn' }
            Write-Wv2Log ("阻止 Edge 装回（可选）：{0}" -f $(if ($st.optimize.edgeBlocked) { '达标' } else { '待办 ' + $st.optimize.pendingExtra.Count + ' 条' }))
            foreach ($p in $st.optimize.pendingExtra) { Write-Wv2Log ("  - " + $p) }
            if ($st.optimize.hints -and $st.optimize.hints.Count -gt 0) {
                Write-Wv2Log ("建议（不影响达标）：{0} 条" -f $st.optimize.hints.Count)
                foreach ($h in $st.optimize.hints) { Write-Wv2Log ("  ~ " + $h) }
            }
            if ($st.optimize.unknown.Count -gt 0) {
                Write-Wv2Log ("需提权才能判定：{0} 项" -f $st.optimize.unknown.Count)
                foreach ($p in $st.optimize.unknown) { Write-Wv2Log ("  ? " + $p) }
            }
            $obj = New-Wv2Result -Action 'status'
            $obj.status = 'ok'
            $obj | Add-Member -NotePropertyName state -NotePropertyValue $st -Force
            $svcText = (($st.optimize.services | ForEach-Object { $_.name + ':' + $_.startType }) -join ',')
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                registered     = $(if ($st.registered) { $st.registered.version } else { '' })
                location       = $(if ($st.registered) { $st.registered.location } else { '' })
                versions       = (($st.versions | ForEach-Object { $_.name }) -join ',')
                running        = $st.runningTotal
                hosts          = (($st.running | ForEach-Object { $_.host + '(' + $_.count + ')' }) -join ';')
                services       = $svcText
                tasks          = $st.optimize.tasks.Count
                edgecore       = $(if ($st.optimize.edgeCore.exists) { 1 } else { 0 })
                optimized      = $(if ($st.optimize.optimized) { 1 } else { 0 })
                pending_frozen = $st.optimize.pending.Count
                pending_edge   = $st.optimize.pendingExtra.Count
                unknown        = $st.optimize.unknown.Count
                hints          = $(if ($st.optimize.hints) { $st.optimize.hints.Count } else { 0 })
                harden_dirs    = (($st.optimize.dirs | Where-Object { $_.hardened -eq $true } | ForEach-Object { $_.path }) -join ';')
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Probe' {
            $sum = Get-Wv2RunningSummary
            $obj = New-Wv2Result -Action 'probe'
            $obj.status = 'ok'
            $obj.running = @($sum.items)
            Write-Wv2Log ("运行中：{0} 个进程 / {1} 个宿主" -f $sum.total, $sum.items.Count)
            foreach ($r in $sum.items) { Write-Wv2Log ("  - {0} × {1}" -f $r.host, $r.count) }
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                running = $sum.total
                hosts   = (($sum.items | ForEach-Object { $_.host + '(' + $_.count + ')' }) -join ';')
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Install' {
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'install' -Version $Version
                $obj.errors = @('需要管理员权限')
                Write-Wv2Log '需要管理员权限（UAC 拒绝或未提权）' 'err'
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            if (-not $Version) { throw 'Install 需要 -Version' }
            if (-not $AlreadyPlaced -and -not $StageDir) { throw 'Install 需要 -StageDir，或加 -AlreadyPlaced' }

            $obj = New-Wv2Result -Action 'install' -Version $Version
            $obj.installedPath = Join-Path $(if ($InstallRoot) { $InstallRoot } else { Get-Wv2ApplicationRoot }) $Version

            # 1) 运行中检查
            $sum = Get-Wv2RunningSummary
            $obj.running = @($sum.items)
            if ($sum.total -gt 0) {
                $reg = Get-Wv2RegisteredVersion
                $sameVersion = ($reg -and $reg.version -eq $Version)
                $blocking = $sameVersion -or (-not $AllowRunning)
                Write-Wv2Log ("检测到 {0} 个 WebView2 进程（宿主：{1}）" -f $sum.total, (($sum.items | ForEach-Object { $_.host }) -join ', ')) 'warn'
                if ($Close) {
                    $mode = if ($ForceClose) { 'force' } else { 'graceful' }
                    $g = Stop-Wv2RunningProcesses -Mode $mode -IncludeUpdater:($Optimize -ne 'keep' -and $Optimize -ne 'none') -TimeoutSec 8
                    $obj.closed = @($g.closed)
                    if ($g.totalAfter -gt 0) {
                        $obj.status = 'failed'
                        $obj.errors = @('仍有程序在使用 WebView2')
                        $obj | Add-Member -NotePropertyName reason -NotePropertyValue 'running-apps' -Force
                        Write-Wv2Log '关闭失败：仍有程序占用运行时' 'err'
                        Write-ResultAndExit -ResultObject $obj -Code 41
                    }
                } elseif ($blocking) {
                    $obj.status = 'failed'
                    $obj.errors = @('有程序正在使用 WebView2，未允许关闭')
                    $obj | Add-Member -NotePropertyName reason -NotePropertyValue 'running-apps' -Force
                    Write-Wv2Log '已中止：请先关闭这些程序（或加 -Close）' 'err'
                    Write-ResultAndExit -ResultObject $obj -Code 41
                } else {
                    Write-Wv2Log '装新版本目录：老进程继续用旧运行时，不打断' 'warn'
                }
            }

            # 2) 文件与注册
            # 可选：铺文件之前先把官方运行时清掉（安装器在 ssInstall 里已单独跑过一次，
            # 这里是为了让面板/脚本走 CLI 时也有同样能力）
            if ($PurgeOfficial -and -not $AlreadyPlaced) {
                $pr = Invoke-Wv2PurgeOfficial -InstallRoot $InstallRoot -Force:$Force -SkipRegistry:$SkipRegistry -WhatIf:$WhatIf
                $obj | Add-Member -NotePropertyName purgedOfficial -NotePropertyValue $pr.status -Force
            }

            if ($AlreadyPlaced) {
                if (-not (Test-Path -LiteralPath $obj.installedPath)) { throw "文件未就位：$($obj.installedPath)" }
                # 记下装之前注册的版本（供面板判断"从哪一版升上来"），并给出 mode 默认值
                $priorReg = Get-Wv2RegisteredVersion
                if ($priorReg) { $obj.previousVersion = $priorReg.version }
                $obj.mode = 'full'
                $n = @(Get-ChildItem -LiteralPath $obj.installedPath -Recurse -File -ErrorAction SilentlyContinue).Count
                $expect = @((Get-Wv2Profile -Version $Version).files).Count
                if ($n -lt $expect) {
                    throw ("运行时目录不完整：{0} 个文件（应有 {1}）。若是同版本重装，删除 {2}\.linked 后重试；否则请重新安装。" -f $n, $expect, $obj.installedPath)
                }
                Write-Wv2Log ("文件已就位：{0} 个（{1}）" -f $n, $obj.installedPath) 'ok'
                if (-not $WhatIf) {
                    Write-Wv2ClientRegistry -Version $Version -Location (Split-Path -Parent $obj.installedPath)
                    # 安装器铺文件的路径不会走 Install-Wv2Runtime，这里也要清理旧版本目录
                    $removed = Remove-Wv2OldVersions -InstallRoot (Split-Path -Parent $obj.installedPath) -KeepOld $KeepOld
                    $obj | Add-Member -NotePropertyName removedVersions -NotePropertyValue @($removed) -Force
                }
            } else {
                $rt = Install-Wv2Runtime -StageDir $StageDir -Version $Version -InstallRoot $InstallRoot -KeepOld $KeepOld -Force:$Force -WhatIf:$WhatIf
                # 只搬该搬的字段：整体覆盖会丢掉前面收集的 running/closed
                $obj.previousVersion = $rt.previousVersion
                $obj.installedPath = $rt.installedPath
                $obj.status = $rt.status
                $obj.mode = $rt.mode
                $obj | Add-Member -NotePropertyName removedVersions -NotePropertyValue @($rt.removedVersions) -Force
            }
            if ($obj.status -eq 'up-to-date') {
                Write-ResultAndExit -ResultObject $obj -Code 10
            }

            # 2.5) 清按用户的 WebView2 残留（HKCU 客户端键 / %LOCALAPPDATA%），否则会盖住机器级安装
            $cleaned = Remove-Wv2PerUserLeftovers -WhatIf:$WhatIf
            $obj | Add-Member -NotePropertyName cleaned -NotePropertyValue $cleaned -Force

            # 3) 优化项
            $undoPath = $null
            if (-not $SkipOptimize -and $Optimize -ne 'none') {
                $opt = Invoke-Wv2Optimize -Mode $Optimize -Harden:$Harden -BlockEdge:$BlockEdge `
                        -EdgeCoreAuto:($EdgeCore -eq 'auto') -NoProgramData:$NoProgramData -WhatIf:$WhatIf
                $obj.optimize = $opt.changes
                $obj.harden = [pscustomobject]@{
                    enabled  = [bool]$Harden
                    dirs     = @($opt.changes.dirs)
                    verified = ($opt.state.optimized -eq $true)
                }
                if (-not $WhatIf) {
                    $undoPath = New-UndoPath
                    Write-Wv2Json -Path $undoPath -Object ([pscustomobject]@{
                        schemaVersion = 1
                        createdAt     = (Get-Date).ToString('o')
                        version       = $Version
                        services      = @($opt.undo | Where-Object { (Has-Prop $_ 'name') -and -not (Has-Prop $_ 'view') -and -not (Has-Prop $_ 'path') })
                        tasks         = @($opt.undo | Where-Object { (Has-Prop $_ 'path') -and (Has-Prop $_ 'name') -and -not (Has-Prop $_ 'view') })
                        policies      = @($opt.undo | Where-Object { (Has-Prop $_ 'view') -and (Has-Prop $_ 'name') -and -not (Has-Prop $_ 'key') })
                        dirs          = @($opt.undo | Where-Object { (Has-Prop $_ 'path') -and -not (Has-Prop $_ 'name') })
                        regvalues     = @($opt.undo | Where-Object { Has-Prop $_ 'key' })
                    })
                    $obj.undoPath = $undoPath
                    Write-Wv2Log ("撤销记录：{0}" -f $undoPath) 'ok'
                }
            } else {
                Write-Wv2Log '优化项已跳过'
            }

            $obj.status = 'ok'
            Write-Wv2Log ("安装完成：{0}" -f $Version) 'ok'

            $usedEdgeRoot = ''
            if (-not $WhatIf) {
                # 可选：装完顺带改成硬链接（-Link auto 自动找同版本便携 Edge；也可直接给路径）
                if ($Link -and $Link -ne 'off') {
                    $edgeRoot = if ($Link -eq 'auto') { Resolve-Wv2EdgeRootAuto -Version $Version -InstallRoot $InstallRoot } else { $Link }
                    if (-not $edgeRoot) {
                        Write-Wv2Log '没找到同版本便携 Edge，保持完整副本（不影响使用）' 'warn'
                    } else {
                        try {
                            $lr = Install-Wv2LinkedRuntime -EdgeRoot $edgeRoot -Version $Version -InstallRoot $InstallRoot `
                                    -FallbackDir $obj.installedPath -SkipRegistry:$SkipRegistry -WhatIf:$WhatIf
                            $usedEdgeRoot = $edgeRoot
                            $obj | Add-Member -NotePropertyName link -NotePropertyValue ([pscustomobject]@{
                                edgeRoot = $edgeRoot
                                status   = $lr.status
                                linked   = @($lr.linked).Count
                                copied   = @($lr.copied).Count
                            }) -Force
                            switch ($lr.status) {
                                'ok'            { Write-Wv2Log ("已改为硬链接：链接 {0} 个、实拷 {1} 个（省约 515 MiB）" -f @($lr.linked).Count, @($lr.copied).Count) 'ok' }
                                'up-to-date'    { Write-Wv2Log '本来就是联动目录，未做改动' }
                                'skipped-inuse' { Write-Wv2Log '目标目录正被占用，本次保持完整副本（运行时正常，只是没去重）' 'warn' }
                                'planned'       { Write-Wv2Log '（演练模式：只列计划）' 'warn' }
                                default         { Write-Wv2Log ("联动未完成：{0}" -f $lr.status) 'warn' }
                            }
                        } catch {
                            Write-Wv2Log ('联动失败，保持完整副本：' + $_.Exception.Message) 'warn'
                        }
                    }
                }

                Write-Wv2LastOptions -Mode $Optimize -Harden:([bool]$Harden) -EdgeCore $EdgeCore -BlockEdge:([bool]$BlockEdge) -Version $Version -EdgeRoot $usedEdgeRoot
            }
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                status  = 'ok'
                version = $Version
                running = $sum.total
                closed  = $obj.closed.Count
                undo    = $(if ($obj.undoPath) { $obj.undoPath } else { '' })
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Uninstall' {
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'uninstall'
                $obj.errors = @('需要管理员权限')
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            $sum = Get-Wv2RunningSummary
            if ($sum.total -gt 0 -and -not $Close) {
                $obj = New-Wv2Result -Action 'uninstall'
                $obj.running = @($sum.items)
                $obj.status = 'failed'
                $obj.errors = @('有程序正在使用 WebView2')
                $obj | Add-Member -NotePropertyName reason -NotePropertyValue 'running-apps' -Force
                Write-Wv2Log '卸载中止：请先关闭使用 WebView2 的程序' 'err'
                Write-ResultAndExit -ResultObject $obj -Code 41
            }
            if ($sum.total -gt 0 -and $Close) {
                $g = Stop-Wv2RunningProcesses -Mode $(if ($ForceClose) { 'force' } else { 'graceful' }) -TimeoutSec 8
                if ($g.totalAfter -gt 0) {
                    $obj = New-Wv2Result -Action 'uninstall'
                    $obj.running = @($g.remaining)   # 与其它分支一致：宿主汇总对象数组，不是整数
                    $obj.status = 'failed'
                    $obj.errors = @('仍有程序在使用 WebView2（托盘程序常忽略关闭请求）')
                    $obj | Add-Member -NotePropertyName reason -NotePropertyValue 'running-apps' -Force
                    Write-Wv2Log '卸载中止：仍有进程占用运行时；如需强制，请加 -ForceClose' 'err'
                    Write-ResultAndExit -ResultObject $obj -Code 41
                }
            }
            # 先还原封堵（策略/ACL/服务），再删运行时；-KeepBlocking 则保留（卸了也不让 Edge 回来）
            if (-not $KeepBlocking) {
                if ($UndoPath -and (Test-Path -LiteralPath $UndoPath)) {
                    Undo-Wv2Optimize -UndoPath $UndoPath -WhatIf:$WhatIf
                } else {
                    Undo-Wv2Optimize -All -WhatIf:$WhatIf
                }
            }
            $obj = Uninstall-Wv2Runtime -InstallRoot $InstallRoot -WhatIf:$WhatIf -SkipRegistry:$SkipRegistry
            $obj.action = 'uninstall'
            $obj | Add-Member -NotePropertyName keptBlocking -NotePropertyValue ([bool]$KeepBlocking) -Force
            if ($CleanHostCache) {
                $cc = Clear-Wv2HostCaches -WhatIf:$WhatIf
                $obj | Add-Member -NotePropertyName hostCaches -NotePropertyValue $cc -Force
            }
            $failCount = @($obj.failedDirs).Count
            $remCount  = @($obj.removedDirs).Count
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                status       = [string]$obj.status
                removed      = $remCount
                failed       = $failCount
                keptBlocking = [int]([bool]$KeepBlocking)
                cacheFreed   = $(if ($CleanHostCache -and $obj.hostCaches) { [long]$obj.hostCaches.freedBytes } else { 0 })
            }
            # 退出码：0=干净；42=有目录没删掉（安装器据此中止卸载，不再假报成功）
            $code = if ($obj.status -eq 'partial') { 42 } else { 0 }
            if ($code -eq 42) { Write-Wv2Log ("卸载未完成：{0} 个目录未能删除（多为仍被占用）" -f $failCount) 'err' }
            Write-ResultAndExit -ResultObject $obj -Code $code
        }

        'Optimize' {
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'optimize'
                $obj.errors = @('需要管理员权限')
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            $opt = Invoke-Wv2Optimize -Mode $Optimize -Harden:$Harden -BlockEdge:$BlockEdge `
                    -EdgeCoreAuto:($EdgeCore -eq 'auto') -NoProgramData:$NoProgramData -WhatIf:$WhatIf
            $obj = New-Wv2Result -Action 'optimize'
            $obj.status = 'ok'
            $obj.optimize = $opt.changes
            $obj | Add-Member -NotePropertyName verified -NotePropertyValue ($opt.state.optimized -eq $true) -Force
            if (-not $WhatIf) {
                $up = New-UndoPath
                Write-Wv2Json -Path $up -Object ([pscustomobject]@{
                    schemaVersion = 1
                    createdAt     = (Get-Date).ToString('o')
                    services      = @($opt.undo | Where-Object { (Has-Prop $_ 'name') -and -not (Has-Prop $_ 'view') -and -not (Has-Prop $_ 'path') })
                    tasks         = @($opt.undo | Where-Object { (Has-Prop $_ 'path') -and (Has-Prop $_ 'name') -and -not (Has-Prop $_ 'view') })
                    policies      = @($opt.undo | Where-Object { (Has-Prop $_ 'view') -and (Has-Prop $_ 'name') -and -not (Has-Prop $_ 'key') })
                    dirs          = @($opt.undo | Where-Object { (Has-Prop $_ 'path') -and -not (Has-Prop $_ 'name') })
                    regvalues     = @($opt.undo | Where-Object { Has-Prop $_ 'key' })
                })
                $obj.undoPath = $up
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Tidy' {
            # 清理"别人的" WebView2 卸载项与它的卸载器文件（典型：作者包留在 64 位视图里的
            # unins000.*，指向的版本目录早已不存在）。只删"死"的，活的不动。
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'tidy'
                $obj.errors = @('需要管理员权限')
                Write-Wv2Log '需要管理员权限' 'err'
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            $root = Get-Wv2EdgeWebViewRoot
            $appRoot = Join-Path $root 'Application'
            $ourKey = '{A1C7F3B2-5E4D-4A8B-9C1E-0F2D3B4A5C6D}_is1'
            $removed = New-Object System.Collections.ArrayList

            $entries = @(Get-Wv2UninstallEntries)
            foreach ($e in $entries) {
                if ($e.key -eq $ourKey) { continue }
                if ($e.displayName -notmatch 'WebView2|EdgeWebView') { continue }
                if ($e.displayVersion -and (Test-Path -LiteralPath (Join-Path $appRoot $e.displayVersion))) {
                    Write-Wv2Log ("保留（版本目录还在）：{0} {1}（视图 {2}）" -f $e.displayName, $e.displayVersion, $e.view)
                    continue
                }
                Write-Wv2Log ("发现死卸载项：{0} {1}（视图 {2}，{3}）" -f $e.displayName, $e.displayVersion, $e.view, $e.uninstallString) 'warn'
                if ($WhatIf) { [void]$removed.Add($e.key); continue }
                try {
                    Remove-Wv2UninstallEntry -View $e.view -Key $e.key
                    Write-Wv2Log ("已删除卸载项：{0}" -f $e.key) 'ok'
                    [void]$removed.Add($e.key)
                } catch { Write-Wv2Log ("删卸载项失败 {0}：{1}" -f $e.key, $_.Exception.Message) 'warn' }
            }

            # 再清孤儿卸载器文件：root 下 unins* 若没有任何卸载项引用，就是别人留下的
            # （-WhatIf 时把"刚才判定要删的条目"也算作已删，否则它们还会被当成引用者）
            $entries2 = @(Get-Wv2UninstallEntries)
            $referenced = @{}
            foreach ($e in $entries2) {
                if ($removed -contains $e.key) { continue }
                # 必须指向我们这棵 EdgeWebView 才算"引用"：别的软件也各有自己的 unins000.exe
                if ($e.uninstallString -and $e.uninstallString.ToLowerInvariant().Contains($root.ToLowerInvariant() + '\')) {
                    if ($e.uninstallString -match '(unins\d+\.exe)') { $referenced[$matches[1].ToLowerInvariant()] = $true }
                }
            }
            foreach ($f in @(Get-ChildItem -LiteralPath $root -File -Filter 'unins*' -ErrorAction SilentlyContinue)) {
                $stemExe = (([IO.Path]::GetFileNameWithoutExtension($f.Name)) + '.exe').ToLowerInvariant()
                if ($referenced.ContainsKey($stemExe)) { continue }
                Write-Wv2Log ("发现孤儿卸载器文件：" + $f.Name) 'warn'
                if ($WhatIf) { [void]$removed.Add($f.Name); continue }
                try {
                    Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                    Write-Wv2Log ("已删除：" + $f.Name) 'ok'
                    [void]$removed.Add($f.Name)
                } catch { Write-Wv2Log ("删文件失败 " + $f.Name + "：" + $_.Exception.Message) 'warn' }
            }

            $obj = New-Wv2Result -Action 'tidy'
            $obj.status = 'ok'
            $obj.installedPath = $root
            $obj | Add-Member -NotePropertyName removedEntries -NotePropertyValue @($removed) -Force
            Write-SimpleOut -Path $SimpleOut -Pairs @{ status = 'ok'; removed = @($removed).Count; root = $root }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Purge' {
            # 清掉机器上"官方"的 WebView2 运行时（首次安装前用）。失败也不报错退出：
            # 清不掉官方不代表我们不能装，只是会留下官方条目。
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'purge'
                $obj.errors = @('需要管理员权限')
                Write-Wv2Log '需要管理员权限' 'err'
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            $pr = Invoke-Wv2PurgeOfficial -InstallRoot $InstallRoot -Force:$Force -SkipRegistry:$SkipRegistry -WhatIf:$WhatIf
            $obj = New-Wv2Result -Action 'purge'
            $obj.status = 'ok'
            $obj | Add-Member -NotePropertyName purgedOfficial -NotePropertyValue $pr.status -Force
            $obj | Add-Member -NotePropertyName purgeMethod -NotePropertyValue $pr.method -Force
            $obj | Add-Member -NotePropertyName removedEntries -NotePropertyValue @($pr.removedEntries) -Force
            $obj | Add-Member -NotePropertyName removedDirs -NotePropertyValue @($pr.removedDirs) -Force
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                status  = 'ok'
                purged  = $pr.status
                method  = $pr.method
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'CleanCaches' {
            # 只清可再生缓存；红线：绝不整目录删 EBWebView（登录态在 Default\Cookies / Local Storage / Network）
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'cleancaches'
                $obj.errors = @('需要管理员权限')
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            $cc = Clear-Wv2HostCaches -WhatIf:$WhatIf
            $obj = New-Wv2Result -Action 'cleancaches'
            $obj.status = 'ok'
            $obj | Add-Member -NotePropertyName hostCaches -NotePropertyValue $cc -Force
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                status  = 'ok'
                hosts   = @($cc.hosts).Count
                removed = [int]$cc.removedCount
                freed   = [long]$cc.freedBytes
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Clean' {
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'clean'
                $obj.errors = @('需要管理员权限')
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            $root = if ($InstallRoot) { $InstallRoot } else { Get-Wv2ApplicationRoot }
            Write-Wv2Log ("清理旧版本目录（保留 {0} 个）：{1}" -f $KeepOld, $root) 'step'
            $removed = @()
            if ($WhatIf) {
                $all = @(Get-Wv2InstalledVersions -InstallRoot $root)
                $keep = @($all | Select-Object -First ([Math]::Max(1, $KeepOld)) | ForEach-Object { $_.Name })
                foreach ($d in ($all | Where-Object { $keep -notcontains $_.Name })) {
                    Write-Wv2Log ("[计划] 删除 " + $d.FullName)
                }
            } else {
                $removed = @(Remove-Wv2OldVersions -InstallRoot $root -KeepOld $KeepOld)
            }
            $obj = New-Wv2Result -Action 'clean'
            $obj.status = 'ok'
            $obj.installedPath = $root
            $obj | Add-Member -NotePropertyName removedVersions -NotePropertyValue @($removed) -Force
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                status  = 'ok'
                removed = @($removed).Count
                root    = $root
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Inbox' {
            # 只读：报告系统 inbox 组件的版本 / 完整性 / 能否建符号链接（面板用它判断能否走"三合一"）
            $info = Get-Wv2InboxInfo
            $obj = New-Wv2Result -Action 'inbox' -Version $info.version
            $obj.status = if ($info.ok) { 'ok' } else { 'failed' }
            $obj | Add-Member -NotePropertyName inbox -NotePropertyValue $info -Force
            if (-not $info.ok) { $obj | Add-Member -NotePropertyName reason -NotePropertyValue $info.reason -Force }
            if ($info.version) {
                Write-Wv2Log ("inbox 版本 {0}：{1} 文件 / {2} MiB" -f $info.version, $info.fileCount, $info.sizeMiB)
                Write-Wv2Log ("组件目录 {0}" -f (Split-Path $info.componentDir -Leaf))
                Write-Wv2Log ("完整性 {0}；可建符号链接 {1}{2}" -f $info.complete, $info.symlinkOk,
                              $(if ($info.symlinkReason) { '（' + $info.symlinkReason + '）' } else { '' }))
            }
            if (-not $info.ok) { Write-Wv2Log ('不可用于三合一：' + $info.reason) 'warn' }
            Write-ResultAndExit -ResultObject $obj -Code $(if ($info.ok) { 0 } else { 20 })
        }

        'Link' {
            # -Link inbox：三合一模式（运行时的 28 个文件做成指向系统 inbox/WinSxS 的单文件符号链接）
            $inboxMode = ($Link -eq 'inbox') -or ($EdgeRoot -eq 'inbox')
            if (-not $Version) {
                if ($inboxMode) {
                    $Version = Get-Wv2InboxVersion
                    if (-not $Version) { throw '拿不到系统 inbox 组件的版本（System32\Microsoft-Edge-WebView\*.manifest）' }
                } else {
                    throw 'Link 需要 -Version'
                }
            }
            if (-not $inboxMode -and -not $EdgeRoot) { throw 'Link 需要 -EdgeRoot（便携包根目录），或 -Link inbox' }
            # -SkipRegistry 表示完全不碰 HKLM（测试用），此时不强制提权
            if (-not (Test-Wv2Admin) -and -not $WhatIf -and -not $SkipRegistry) {
                $obj = New-Wv2Result -Action 'link' -Version $Version
                $obj.errors = @('需要管理员权限')
                Write-ResultAndExit -ResultObject $obj -Code 40
            }

            $obj = New-Wv2Result -Action 'link' -Version $Version
            $obj.mode = 'link'
            $reg = Get-Wv2RegisteredVersion
            $obj.previousVersion = if ($reg) { $reg.version } else { $null }
            $obj.installedPath = Join-Path $(if ($InstallRoot) { $InstallRoot } else { Get-Wv2ApplicationRoot }) $Version

            # 只有"真的有进程在用这个版本目录"才需要关闭；目录存在但没人用可以直接重建
            $targetExists = Test-Path -LiteralPath $obj.installedPath
            $targetInUse = if ($targetExists) { Test-Wv2VersionInUse -VersionDir $obj.installedPath } else { $false }
            $sum = Get-Wv2RunningSummary
            $obj.running = @($sum.items)
            if ($sum.total -gt 0) {
                Write-Wv2Log ("检测到 {0} 个 WebView2 进程（宿主：{1}）" -f $sum.total, (($sum.items | ForEach-Object { $_.host }) -join ', ')) 'warn'
                if ($Close) {
                    $g = Stop-Wv2RunningProcesses -Mode $(if ($ForceClose) { 'force' } else { 'graceful' }) -TimeoutSec 8
                    $obj.closed = @($g.closed)
                    if ($g.totalAfter -gt 0) {
                        $obj.status = 'failed'; $obj.errors = @('仍有程序在使用 WebView2')
                        $obj | Add-Member -NotePropertyName reason -NotePropertyValue 'running-apps' -Force
                        Write-ResultAndExit -ResultObject $obj -Code 41
                    }
                } elseif ($targetInUse) {
                    # 不再在这里拦成失败：目录被占用时 Link 会"保留现状 + 按契约翻 pv"，
                    # 只有实在换不上去才降级（返回 link-skipped-inuse / 退出码 0）
                    Write-Wv2Log '目标目录正被占用，交给联动逻辑处理（保留现状，必要时跳过本次去重）' 'warn'
                } else {
                    Write-Wv2Log '目标目录没有进程占用，继续（不打断其它程序）' 'warn'
                }
            }

            # 没给 -FallbackDir 但给了 -PayloadZip：直接从 zip 里抽那两个必须实拷的文件
            $fbDir = $FallbackDir
            $tempFb = $null
            if (-not $fbDir -and $PayloadZip) {
                $tempFb = Join-Path $env:TEMP ('wv2fb-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
                New-Item -ItemType Directory -Force -Path $tempFb | Out-Null
                try {
                    $prof = Get-Wv2Profile -Version $Version
                    [void](Expand-Wv2FallbackFromZip -ZipPath $PayloadZip -Version $Version -Profile $prof -OutDir $tempFb)
                    $fbDir = $tempFb
                } catch {
                    Remove-Item -LiteralPath $tempFb -Recurse -Force -ErrorAction SilentlyContinue
                    $obj.status = 'failed'
                    $obj.errors = @($_.Exception.Message)
                    Write-Wv2Log ('从 zip 取 fallback 失败：' + $_.Exception.Message) 'err'
                    Write-ResultAndExit -ResultObject $obj -Code 20
                }
            }

            $lr = $null
            try {
                if ($inboxMode) {
                    $lr = Install-Wv2InboxLinkedRuntime -Version $Version -InstallRoot $InstallRoot `
                            -SkipRegistry:$SkipRegistry -WhatIf:$WhatIf
                    $lr | Add-Member -NotePropertyName copied     -NotePropertyValue @()              -Force
                    $lr | Add-Member -NotePropertyName edgeDir    -NotePropertyValue $lr.componentDir -Force
                    $lr | Add-Member -NotePropertyName sameVolume -NotePropertyValue $true           -Force
                } else {
                    $lr = Install-Wv2LinkedRuntime -EdgeRoot $EdgeRoot -Version $Version -InstallRoot $InstallRoot `
                            -FallbackDir $fbDir -Force:$Force -SkipRegistry:$SkipRegistry -WhatIf:$WhatIf
                }
            } catch {
                $obj.status = 'failed'
                $obj.errors = @($_.Exception.Message)
                Write-Wv2Log ('联动失败：' + $_.Exception.Message) 'err'
                Write-ResultAndExit -ResultObject $obj -Code 20
            } finally {
                if ($tempFb) { Remove-Item -LiteralPath $tempFb -Recurse -Force -ErrorAction SilentlyContinue }
            }

            $obj | Add-Member -NotePropertyName linked -NotePropertyValue @($lr.linked) -Force
            $obj | Add-Member -NotePropertyName copied -NotePropertyValue @($lr.copied) -Force
            $obj | Add-Member -NotePropertyName edgeDir -NotePropertyValue $lr.edgeDir -Force
            $obj | Add-Member -NotePropertyName sameVolume -NotePropertyValue $lr.sameVolume -Force

            if ($lr.status -eq 'up-to-date') {
                $obj.status = 'up-to-date'
                Write-Wv2Log '已是同版本联动目录，无需重建' 'ok'
                Write-ResultAndExit -ResultObject $obj -Code 10
            }
            if ($lr.status -eq 'skipped-inuse') {
                $obj.status = 'ok'
                $obj.mode = 'link-skipped-inuse'
                Write-Wv2Log '目标目录正被占用，本次保完整副本（运行时正常，只是没去重）' 'warn'
                Write-ResultAndExit -ResultObject $obj -Code 0
            }
            if ($lr.status -eq 'planned') {
                $obj.status = 'ok'
                Write-Wv2Log '（演练模式：只列计划，未改任何文件）' 'warn'
                Write-ResultAndExit -ResultObject $obj -Code 0
            }
            if ($lr.status -eq 'needs-admin') {
                $obj.status = 'failed'
                $obj.errors = @('三合一模式需要管理员权限（创建符号链接需要 SeCreateSymbolicLinkPrivilege）')
                $obj | Add-Member -NotePropertyName reason -NotePropertyValue 'needs-admin' -Force
                Write-Wv2Log '需要管理员权限：请用管理员窗口重跑' 'err'
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            if ($lr.status -eq 'missing-source') {
                $obj.status = 'failed'
                $obj.errors = @('inbox 里缺少需要的文件：' + (@($lr.missing) -join ', '))
                $obj | Add-Member -NotePropertyName reason -NotePropertyValue 'inbox-incomplete' -Force
                $obj | Add-Member -NotePropertyName missing -NotePropertyValue @($lr.missing) -Force
                Write-ResultAndExit -ResultObject $obj -Code 20
            }
            $obj.status = 'ok'
            Write-Wv2Log ("联动完成：{0}（链接 {1} / 实拷 {2}）" -f $Version, @($lr.linked).Count, @($lr.copied).Count) 'ok'
            if ($EdgeRoot) { Set-Wv2LastEdgeRoot -EdgeRoot $EdgeRoot }
            if (-not $SkipRegistry) {
                $removed = @(Remove-Wv2OldVersions -InstallRoot (Split-Path -Parent $obj.installedPath) -KeepOld $KeepOld)
                $obj | Add-Member -NotePropertyName removedVersions -NotePropertyValue @($removed) -Force
            }
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                status = 'ok'
                version = $Version
                linked  = @($lr.linked).Count
                copied  = @($lr.copied).Count
                edgedir = $lr.edgeDir
            }
            Write-ResultAndExit -ResultObject $obj -Code 0
        }

        'Restore' {
            if (-not (Test-Wv2Admin) -and -not $WhatIf) {
                $obj = New-Wv2Result -Action 'restore'
                $obj.errors = @('需要管理员权限')
                Write-ResultAndExit -ResultObject $obj -Code 40
            }
            if (-not $UndoPath) {
                $dir = Join-Path $script:Wv2StateDir 'undo'
                if (Test-Path -LiteralPath $dir) {
                    $latest = Get-ChildItem -LiteralPath $dir -Filter 'undo-*.json' -ErrorAction SilentlyContinue |
                              Sort-Object Name -Descending | Select-Object -First 1
                    if ($latest) { $UndoPath = $latest.FullName }
                }
            }
            if (-not $UndoPath) { throw '找不到 undo 记录（-UndoPath 未给且目录为空）' }
            Undo-Wv2Optimize -UndoPath $UndoPath -WhatIf:$WhatIf
            $obj = New-Wv2Result -Action 'restore'
            $obj.status = 'ok'
            $obj.undoPath = $UndoPath
            Write-ResultAndExit -ResultObject $obj -Code 0
        }
    }
} catch {
    Write-Wv2Log ('失败：' + $_.Exception.Message) 'err'
    if ($_.ScriptStackTrace) { Write-Wv2Log ('位置：' + $_.ScriptStackTrace) 'err' }
    $obj = New-Wv2Result -Action $Action.ToLower()
    $obj.errors = @($_.Exception.Message)
    # 关键：异常路径也要写 SimpleOut，否则安装器只会看到"脚本未返回状态"，拿不到真正原因
    if ($SimpleOut) {
        try {
            Write-SimpleOut -Path $SimpleOut -Pairs @{
                status  = 'failed'
                code    = 2
                reason  = $_.Exception.Message
                version = $(if ($Version) { $Version } else { '' })
                errors  = $_.Exception.Message
            }
        } catch { }
    }
    if ($Result) {
        $obj.logPath = $script:Wv2LogFile
        $obj.finishedAt = (Get-Date).ToString('o')
        try { Write-Wv2Json -Path $Result -Object $obj }
        catch { try { Write-Wv2Log ("结果 JSON 写不出去：{0}" -f $_.Exception.Message) 'warn' } catch { } }
    }
    exit 2
}
