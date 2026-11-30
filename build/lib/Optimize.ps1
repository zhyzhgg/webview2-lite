#Requires -Version 5.1
<#
  webview2-lite · 优化项（"强力封堵"）
  五层：服务 / 更新器进程 / 计划任务 / 策略 / 目录 ACL 硬化（+ 可选删 EdgeCore）。
  设计原则：先探测、先记录 undo，再做；-WhatIf 只报告不动手；每层失败互不阻断。
  来源：目录 ACL 硬化思路来自用户 2026-11-28 在本机实施的 Vikindor/disable-edge-updates 方案，
        本项目按需重写为可编排、可还原的形式。
#>

# ---------------- 注册表（分 32/64 视图） ----------------
function Get-Wv2PolicyPaths {
    # 注意：RegistryView 已负责 32/64 映射，两者用同一个逻辑路径；
    # 32 视图会自动落到 HKLM\SOFTWARE\WOW6432Node\...，不能再手写 WOW6432Node 前缀（会双重嵌套）。
    return @(
        [pscustomobject]@{ View = '64'; Key = $script:Wv2PolicyKey; Display = 'HKLM\SOFTWARE\Policies\Microsoft\EdgeUpdate' }
        [pscustomobject]@{ View = '32'; Key = $script:Wv2PolicyKey; Display = 'HKLM\SOFTWARE\WOW6432Node\Policies\Microsoft\EdgeUpdate（32 位视图）' }
    )
}

function Open-Wv2RegKey {
    param([ValidateSet('32', '64')][string]$View, [Parameter(Mandatory)][string]$Key, [switch]$Writable)
    $rv = if ($View -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $rv)
    try {
        # 只返回子键；base 必须释放，否则长驻调用会积累句柄（子键在 base 关闭后仍有效）
        return $base.OpenSubKey($Key, [bool]$Writable)
    } finally { $base.Close() }
}

function Get-Wv2PolicyValue {
    param([ValidateSet('32', '64')][string]$View, [string]$Name)
    $paths = Get-Wv2PolicyPaths
    $p = $paths | Where-Object { $_.View -eq $View } | Select-Object -First 1
    $k = Open-Wv2RegKey -View $View -Key $p.Key
    if (-not $k) { return $null }
    try {
        $v = $k.GetValue($Name, $null)
        if ($null -eq $v) { return $null }
        return [int]$v
    } finally { $k.Close() }
}

function Set-Wv2PolicyDword {
    param(
        [ValidateSet('32', '64')][string]$View, [string]$Name, [int]$Value,
        [System.Collections.ArrayList]$Undo, [switch]$WhatIf
    )
    $paths = Get-Wv2PolicyPaths
    $p = $paths | Where-Object { $_.View -eq $View } | Select-Object -First 1
    $prev = Get-Wv2PolicyValue -View $View -Name $Name
    if ($Undo -and $prev -eq $Value) {
        # 已一致，不记 undo
    } elseif ($Undo) {
        [void]$Undo.Add([pscustomobject]@{ view = $View; name = $Name; existed = ($null -ne $prev); value = $prev })
    }
    if ($prev -eq $Value) { return $false }
    if ($WhatIf) { Write-Wv2Log ("[计划] 策略 {0} {1} = {2}" -f $p.Display, $Name, $Value); return $true }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        $(if ($View -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }))
    $k = $base.CreateSubKey($p.Key)
    try { $k.SetValue($Name, $Value, [Microsoft.Win32.RegistryValueKind]::DWord) } finally { $k.Close(); $base.Close() }
    Write-Wv2Log ("策略 {0} {1} = {2}" -f $p.Display, $Name, $Value) 'ok'
    return $true
}

# ---------------- 目录 ----------------
function Get-Wv2EdgeUpdateDirs {
    $cands = New-Object System.Collections.Generic.List[string]
    foreach ($envName in 'ProgramW6432', 'ProgramFiles', 'ProgramFiles(x86)') {
        $root = [Environment]::GetEnvironmentVariable($envName)
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        $cands.Add((Join-Path $root 'Microsoft\EdgeUpdate'))
    }
    $cands.Add((Join-Path $env:ProgramData 'Microsoft\EdgeUpdate'))
    $seen = @{}
    $out = New-Object System.Collections.ArrayList
    foreach ($c in $cands) {
        $k = $c.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        [void]$out.Add($c)
    }
    return @($out)
}

function Get-Wv2AceSid {
    <#
      .SYNOPSIS
        取 ACE 的 SID 字符串。IdentityReference.Translate 在某些机器上会因无法解析身份而抛
        "Some or all identity references could not be translated"，这里兜底成 SID 字面值。
    #>
    param($Ace)
    try { return $Ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { }
    $raw = [string]$Ace.IdentityReference
    if ($raw -match '^S-1(-\d+)+$') { return $raw }
    return ''
}

function Test-Wv2DirHardened {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ path = $Path; exists = $false; protected = $false; denyAll = $false; adminFull = $false; hardened = $false; note = '目录不存在' }
    }
    try { $acl = Get-Acl -LiteralPath $Path } catch {
        # 非提权读不到 ACL：本身就是"已被封堵"的强信号，但不能当作已验证
        return [pscustomobject]@{ path = $Path; exists = $true; protected = $null; denyAll = $null; adminFull = $null; hardened = $null; note = 'ACL 不可读（多为已封堵）' }
    }
    $deny = @($acl.Access | Where-Object {
        (Get-Wv2AceSid $_) -eq 'S-1-1-0' -and
        $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Deny -and
        (($_.FileSystemRights -band ([Security.AccessControl.FileSystemRights]::Write -bor [Security.AccessControl.FileSystemRights]::ExecuteFile)) -eq
         ([Security.AccessControl.FileSystemRights]::Write -bor [Security.AccessControl.FileSystemRights]::ExecuteFile))
    })
    $admin = @($acl.Access | Where-Object {
        (Get-Wv2AceSid $_) -eq 'S-1-5-32-544' -and
        $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
        (($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -eq [Security.AccessControl.FileSystemRights]::FullControl)
    })
    return [pscustomobject]@{
        path      = $Path
        exists    = $true
        protected = [bool]$acl.AreAccessRulesProtected
        denyAll   = ($deny.Count -gt 0)
        adminFull = ($admin.Count -gt 0)
        hardened  = ([bool]$acl.AreAccessRulesProtected -and $deny.Count -gt 0 -and $admin.Count -gt 0)
        note      = ''
    }
}

function Invoke-Wv2Icacls {
    param([string[]]$Arguments, [switch]$IgnoreError)
    $out = & icacls.exe @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $IgnoreError) {
        throw ("icacls " + ($Arguments -join ' ') + " 失败（$code）：" + (($out | Out-String).Trim()))
    }
    return $out
}

function Set-Wv2DirHardened {
    param([Parameter(Mandatory)][string]$Path, [System.Collections.ArrayList]$Undo, [switch]$WhatIf)
    $exists = Test-Path -LiteralPath $Path
    $hadFiles = 0
    if ($exists) { $hadFiles = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue).Count }
    if ($Undo) { [void]$Undo.Add([pscustomobject]@{ path = $Path; existed = $exists; hadEntries = $hadFiles }) }

    if ($WhatIf) {
        Write-Wv2Log ("[计划] 硬化目录 {0}（存在={1}，现有条目 {2}）：takeown → 清空 → 禁继承 → Admins:F → Everyone deny(W,X)" -f $Path, $exists, $hadFiles)
        return [pscustomobject]@{ path = $Path; existed = $exists; action = 'planned' }
    }

    if ($exists) {
        & takeown.exe /f $Path /r /d y *> $null
        Invoke-Wv2Icacls -Arguments @($Path, '/grant', '*S-1-5-32-544:F', '/t') -IgnoreError | Out-Null
        Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    } else {
        New-Item -ItemType Directory -Force -Path $Path | Out-Null
    }
    Invoke-Wv2Icacls -Arguments @($Path, '/inheritance:r') -IgnoreError | Out-Null
    Invoke-Wv2Icacls -Arguments @($Path, '/grant:r', '*S-1-5-32-544:(OI)(CI)F') -IgnoreError | Out-Null
    Invoke-Wv2Icacls -Arguments @($Path, '/deny', '*S-1-1-0:(OI)(CI)(W,X)') -IgnoreError | Out-Null
    Write-Wv2Log ("已硬化目录：$Path（原 ${hadFiles} 项已清空）") 'ok'
    return [pscustomobject]@{ path = $Path; existed = $exists; action = 'hardened' }
}

# ---------------- 探测 ----------------
function Get-Wv2OptimizeState {
    $dirs = @(Get-Wv2EdgeUpdateDirs | ForEach-Object {
        $exists = Test-Path -LiteralPath $_
        $count = 0
        if ($exists) { $count = @(Get-ChildItem -LiteralPath $_ -Recurse -File -Force -ErrorAction SilentlyContinue).Count }
        $h = Test-Wv2DirHardened -Path $_
        [pscustomobject]@{ path = $_; exists = $exists; fileCount = $count; hardened = $h.hardened; aclNote = $h.note }
    })

    $services = @('edgeupdate', 'edgeupdatem') | ForEach-Object {
        $s = Get-Service -Name $_ -ErrorAction SilentlyContinue
        if ($s) { [pscustomobject]@{ name = $_; exists = $true; status = [string]$s.Status; startType = [string]$s.StartType } }
        else { [pscustomobject]@{ name = $_; exists = $false; status = 'missing'; startType = 'missing' } }
    }

    $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue |
               Where-Object { $_.TaskName -like 'MicrosoftEdgeUpdateTask*' } |
               ForEach-Object { [pscustomobject]@{ path = $_.TaskPath; name = $_.TaskName; state = [string]$_.State } })

    $policyNames = @('AutoUpdateCheckPeriodMinutes', 'UpdateDefault',
                     ('Update' + $script:Wv2ClientGuid), ('Install' + $script:Wv2ClientGuid),
                     ('Update' + $script:Wv2EdgeGuid), ('Install' + $script:Wv2EdgeGuid))
    $policies = @(foreach ($v in '64', '32') {
        foreach ($n in $policyNames) {
            [pscustomobject]@{ view = $v; name = $n; value = (Get-Wv2PolicyValue -View $v -Name $n) }
        }
    })

    $edgeCore = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft\EdgeCore'
    # 「阻止 Edge 装回」的**兼容写入**：DoNotUpdateToEdgeWithChromium 是 EdgeHTML→Chromium 迁移时代的老键，
    # 现行微软 Edge Update 政策文档里已经没有这一条（实测 2026-11-30 抓全文检索 0 命中），现代系统上写了接近空转。
    # 所以：继续写（老系统可能还认）、继续展示，但**不再当作封堵欠账**去报。
    $blockVals = @{}
    foreach ($v in '32', '64') {
        $k = Open-Wv2RegKey -View $v -Key 'SOFTWARE\Microsoft\EdgeUpdate'
        if (-not $k) { $blockVals[$v] = $null; continue }
        try { $blockVals[$v] = $k.GetValue('DoNotUpdateToEdgeWithChromium', $null) } finally { $k.Close() }
    }
    $blockBadViews = @($blockVals.Keys | Where-Object { $null -eq $blockVals[$_] -or [int]$blockVals[$_] -ne 1 } | Sort-Object)
    $blockOk = ($blockBadViews.Count -eq 0)
    $blockVal = if ($blockOk) { 1 } else { $blockVals['32'] }

    # 两组目标分开算：
    #   frozen  = 「把 WebView2 冻在已装版本、不让更新器覆盖」——这是本项目的主目标
    #   edge    = 「顺手把 Edge 也拦在外面」——另一个目标，Edge 已卸载时不必须
    #   unknown = 非提权读不到 ACL 的目录：既不能算达标，也不能算未做
    $pendingFrozen = New-Object System.Collections.ArrayList
    $pendingEdge = New-Object System.Collections.ArrayList
    $unknown = New-Object System.Collections.ArrayList
    $hints = New-Object System.Collections.ArrayList

    foreach ($s in $services) {
        if ($s.exists -and $s.startType -ne 'Disabled') { [void]$pendingFrozen.Add("服务 $($s.name) 仍为 $($s.startType)") }
    }
    if ($tasks.Count -gt 0) { [void]$pendingFrozen.Add("仍有 $($tasks.Count) 个 EdgeUpdate 计划任务") }

    foreach ($d in $dirs) {
        if ($d.hardened -eq $true) { continue }
        if ($null -eq $d.hardened) {
            [void]$unknown.Add(("目录 {0} —— ACL 不可读（需提权复核）" -f $d.path))
            continue
        }
        if (-not $d.exists) {
            # 目录被删除本身也算一种处理（"删除"模式就是这个结果），不列入欠账；
            # 但"空目录 + 封堵"更硬（更新器以 SYSTEM 运行时能重建目录），作为建议单独提示。
            [void]$hints.Add(("目录 {0} 不存在：若想更硬，可改为空目录 + 封堵" -f $d.path))
            continue
        }
        [void]$pendingFrozen.Add(("目录 {0} —— 目录存在但未封堵" -f $d.path))
    }

    foreach ($p in $policies) {
        if ($p.value -eq 0) { continue }
        $vt = if ($null -eq $p.value) { '未设置' } else { [string]$p.value }
        $msg = "策略 {0} 视图 {1} = {2}" -f $p.name, $p.view, $vt
        if ($p.name -like ('*' + $script:Wv2EdgeGuid)) { [void]$pendingEdge.Add($msg) }
        else { [void]$pendingFrozen.Add($msg) }
    }

    $edgeCoreExists = Test-Path -LiteralPath $edgeCore
    if ($edgeCoreExists) { [void]$pendingEdge.Add("EdgeCore 目录仍存在：$edgeCore") }
    if (-not $blockOk) {
        # 只提示、不算欠账：这条键在现行系统上不生效，别把"没写成功"当成封堵失败
        [void]$hints.Add('DoNotUpdateToEdgeWithChromium 未设为 1（视图 ' + ($blockBadViews -join '/') +
                         '）—— 这是历史兼容键，现行 Edge Update 已不再使用，不影响封堵效果')
    }

    return [pscustomobject]@{
        services      = @($services)
        tasks         = @($tasks)
        policies      = @($policies)
        dirs          = @($dirs)
        edgeCore      = [pscustomobject]@{ path = $edgeCore; exists = $edgeCoreExists }
        blockEdge     = [pscustomobject]@{ doNotUpdateToEdgeWithChromium = $blockVal }
        pending       = @($pendingFrozen)      # 冻结组（主目标）
        pendingExtra  = @($pendingEdge)        # 阻止 Edge 装回（可选目标）
        unknown       = @($unknown)            # 需提权才能判定
        hints         = @($hints)              # 不影响达标、但更稳的做法
        optimized     = ($pendingFrozen.Count -eq 0)
        edgeBlocked   = ($pendingEdge.Count -eq 0)
    }
}

# ---------------- 执行 ----------------
function Invoke-Wv2Optimize {
    <#
      .PARAMETER Mode
        delete  = 停用并删除更新服务与计划任务（+ 按 Harden 决定目录去留）
        disable = 停用服务（改 Disabled）并删计划任务
        keep    = 不动服务与任务
        none    = 整块跳过
    #>
    param(
        [ValidateSet('delete', 'disable', 'keep', 'none')][string]$Mode = 'delete',
        [switch]$Harden,
        [switch]$BlockEdge,
        [switch]$EdgeCoreAuto,
        [switch]$NoProgramData,
        [switch]$WhatIf
    )
    $undo = New-Object System.Collections.ArrayList
    $changes = [pscustomobject]@{
        mode        = $Mode
        harden      = [bool]$Harden
        blockEdge   = [bool]$BlockEdge
        services    = @()
        tasks       = @()
        policies    = @()
        dirs        = @()
        edgeCore    = $null
        processes   = @()
        verified    = $false
    }

    if ($Mode -eq 'none' -and -not $Harden -and -not $BlockEdge -and -not $EdgeCoreAuto) {
        Write-Wv2Log '优化项：全部跳过（-Optimize none）'
        return [pscustomobject]@{ changes = $changes; undo = @() }
    }

    # L1 服务
    if ($Mode -eq 'delete' -or $Mode -eq 'disable') {
        $svcChanges = New-Object System.Collections.ArrayList
        foreach ($name in 'edgeupdate', 'edgeupdatem') {
            $s = Get-Service -Name $name -ErrorAction SilentlyContinue
            if ($s) {
                if ($Mode -eq 'disable' -and [string]$s.StartType -eq 'Disabled' -and [string]$s.Status -eq 'Stopped') {
                    Write-Wv2Log ("服务 {0} 已是 Stopped/Disabled，跳过" -f $name)
                    continue
                }
                if ($Mode -eq 'delete' -and [string]$s.StartType -eq 'Disabled' -and [string]$s.Status -eq 'Stopped') {
                    Write-Wv2Log ("服务 {0} 已停用，按「删除」继续" -f $name)
                }
                # 记下 ImagePath：删除后要能重建（否则卸载还原时只能干瞪眼）
                $imgPath = ''
                try {
                    $imgPath = [string](Get-ItemProperty -LiteralPath ("HKLM:\SYSTEM\CurrentControlSet\Services\" + $name) -Name ImagePath -ErrorAction Stop).ImagePath
                } catch { }
                [void]$undo.Add([pscustomobject]@{ name = $name; existed = $true; startType = [string]$s.StartType; deleted = ($Mode -eq 'delete'); imagePath = $imgPath })
                if ($WhatIf) { Write-Wv2Log ("[计划] 服务 {0}：停止 + {1}" -f $name, $(if ($Mode -eq 'delete') { '删除' } else { '改 Disabled' })) }
                else {
                    try { Stop-Service -Name $name -Force -ErrorAction Stop } catch { Write-Wv2Log ("停止服务 $name 失败：" + $_.Exception.Message) 'warn' }
                    if ($Mode -eq 'delete') {
                        $o = & sc.exe delete $name 2>&1
                        if ($LASTEXITCODE -notin 0, 1060) { Write-Wv2Log ("删除服务 $name 返回 $LASTEXITCODE：" + (($o | Out-String).Trim())) 'warn' }
                        else { Write-Wv2Log "服务 $name 已删除" 'ok' }
                    } else {
                        try { Set-Service -Name $name -StartupType Disabled -ErrorAction Stop; Write-Wv2Log "服务 $name 已禁用" 'ok' } catch { Write-Wv2Log ("禁用服务 $name 失败：" + $_.Exception.Message) 'warn' }
                    }
                }
                [void]$svcChanges.Add($name)
            }
        }
        $changes.services = @($svcChanges)
    }

    # L2 更新器进程（只在真要动更新器时才结束它）
    $upd = @()
    if ($Mode -eq 'delete' -or $Mode -eq 'disable' -or $Harden) { $upd = @(Get-Wv2UpdaterProcesses) }
    if ($upd.Count -gt 0) {
        if ($WhatIf) { Write-Wv2Log ("[计划] 结束 $($upd.Count) 个 MicrosoftEdgeUpdate.exe 进程") }
        else {
            # 只结束更新器本身。走 Stop-Wv2RunningProcesses 会先 CloseMainWindow 关掉
            # 所有用 WebView2 的宿主应用（并对 webview 进程强杀），代价远大于收益。
            $killed = New-Object System.Collections.ArrayList
            foreach ($u in $upd) {
                try {
                    if (-not (Get-Process -Id $u.pid -ErrorAction SilentlyContinue)) { continue }
                    Stop-Process -Id $u.pid -Force -ErrorAction Stop
                    [void]$killed.Add([pscustomobject]@{ pid = $u.pid; host = 'MicrosoftEdgeUpdate.exe'; how = 'force' })
                } catch { Write-Wv2Log ("结束更新器进程失败（PID {0}）：{1}" -f $u.pid, $_.Exception.Message) 'warn' }
            }
            $changes.processes = @($killed)
        }
    }

    # L3 计划任务（keep = 不动服务和任务，所以这里也要受 Mode 控制）
    $taskChanges = New-Object System.Collections.ArrayList
    if ($Mode -eq 'delete' -or $Mode -eq 'disable') {
    for ($pass = 1; $pass -le 3; $pass++) {
        $ts = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'MicrosoftEdgeUpdateTask*' })
        if ($ts.Count -eq 0) { break }
        foreach ($t in $ts) {
            [void]$undo.Add([pscustomobject]@{ path = $t.TaskPath; name = $t.TaskName })
            [void]$taskChanges.Add(($t.TaskPath + $t.TaskName))
            if ($WhatIf) { Write-Wv2Log ("[计划] 删除计划任务 $($t.TaskPath)$($t.TaskName)") ; continue }
            try {
                Stop-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
                Write-Wv2Log ("已删除计划任务 $($t.TaskPath)$($t.TaskName)") 'ok'
            } catch { Write-Wv2Log ("删除计划任务 $($t.TaskPath)$($t.TaskName) 失败：" + $_.Exception.Message) 'warn' }
        }
        if ($WhatIf) { break }   # 演练模式不会真删，循环 3 轮只会重复记录
    }
    }
    $changes.tasks = @($taskChanges)

    # L4 策略
    $written = New-Object System.Collections.ArrayList
    $plan = @(
        @{ name = 'AutoUpdateCheckPeriodMinutes'; value = 0 }
        @{ name = 'UpdateDefault'; value = 0 }
        @{ name = ('Update' + $script:Wv2ClientGuid); value = 0 }
        @{ name = ('Install' + $script:Wv2ClientGuid); value = 0 }
    )
    if ($BlockEdge) {
        $plan += @{ name = ('Update' + $script:Wv2EdgeGuid); value = 0 }
        $plan += @{ name = ('Install' + $script:Wv2EdgeGuid); value = 0 }
    }
    foreach ($view in '64', '32') {
        foreach ($item in $plan) {
            if (Set-Wv2PolicyDword -View $view -Name $item.name -Value $item.value -Undo $undo -WhatIf:$WhatIf) {
                [void]$written.Add([pscustomobject]@{ view = $view; name = $item.name; value = $item.value })
            }
        }
    }
    $changes.policies = @($written)

    if ($BlockEdge) {
        foreach ($view in '64', '32') {
            # Registry32 视图已自动映射到 WOW6432Node，不能再手写前缀（否则变成 WOW6432Node\WOW6432Node，访问被拒）
            $keyPath = 'SOFTWARE\Microsoft\EdgeUpdate'
            $prev = $null; $k = Open-Wv2RegKey -View $view -Key $keyPath
            if ($k) { try { $prev = $k.GetValue('DoNotUpdateToEdgeWithChromium', $null) } finally { $k.Close() } }
            [void]$undo.Add([pscustomobject]@{ kind = 'regvalue'; view = $view; key = $keyPath; name = 'DoNotUpdateToEdgeWithChromium'; existed = ($null -ne $prev); value = $prev })
            if ($prev -eq 1) { continue }
            if ($WhatIf) { Write-Wv2Log ("[计划] 写 $keyPath\DoNotUpdateToEdgeWithChromium = 1") ; continue }
            try {
                $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                    [Microsoft.Win32.RegistryHive]::LocalMachine,
                    $(if ($view -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }))
                $nk = $base.CreateSubKey($keyPath)
                try { $nk.SetValue('DoNotUpdateToEdgeWithChromium', 1, [Microsoft.Win32.RegistryValueKind]::DWord) } finally { $nk.Close(); $base.Close() }
                Write-Wv2Log ("已写视图 $view：$keyPath\DoNotUpdateToEdgeWithChromium = 1（历史兼容键，现行系统不生效）") 'ok'
            } catch {
                # 这一层失败不该拖垮整次安装：记警告，继续硬化目录
                Write-Wv2Log ("写 DoNotUpdateToEdgeWithChromium（视图 $view）失败：" + $_.Exception.Message) 'warn'
            }
        }
    }

    # L5 目录
    $dirResults = New-Object System.Collections.ArrayList
    $dirs = @(Get-Wv2EdgeUpdateDirs)
    if ($NoProgramData) { $dirs = @($dirs | Where-Object { $_ -notlike '*\ProgramData\*' }) }
    foreach ($d in $dirs) {
        if ($Harden) {
            [void]$dirResults.Add((Set-Wv2DirHardened -Path $d -Undo $undo -WhatIf:$WhatIf))
        } elseif ($Mode -eq 'delete') {
            $exists = Test-Path -LiteralPath $d
            [void]$undo.Add([pscustomobject]@{ kind = 'dir'; path = $d; existed = $exists })
            if ($exists) {
                if ($WhatIf) { Write-Wv2Log ("[计划] 删除目录 $d") }
                else {
                    & takeown.exe /f $d /r /d y *> $null
                    Invoke-Wv2Icacls -Arguments @($d, '/grant', '*S-1-5-32-544:F', '/t') -IgnoreError | Out-Null
                    Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
                    Write-Wv2Log ("已删除目录：$d") 'ok'
                }
                [void]$dirResults.Add([pscustomobject]@{ path = $d; existed = $true; action = 'removed' })
            }
        }
    }
    $changes.dirs = @($dirResults)

    # 可选：删 EdgeCore
    if ($EdgeCoreAuto) {
        $ec = Join-Path ([Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) 'Microsoft\EdgeCore'
        if (Test-Path -LiteralPath $ec) {
            [void]$undo.Add([pscustomobject]@{ kind = 'dir'; path = $ec; existed = $true })
            if ($WhatIf) { Write-Wv2Log "[计划] 删除 EdgeCore 目录 $ec" }
            else {
                & takeown.exe /f $ec /r /d y *> $null
                Invoke-Wv2Icacls -Arguments @($ec, '/grant', '*S-1-5-32-544:F', '/t') -IgnoreError | Out-Null
                Remove-Item -LiteralPath $ec -Recurse -Force -ErrorAction SilentlyContinue
                Write-Wv2Log "已删除 EdgeCore 目录" 'ok'
            }
            $changes.edgeCore = [pscustomobject]@{ path = $ec; action = 'removed' }
        } else {
            $changes.edgeCore = [pscustomobject]@{ path = $ec; action = 'skipped-absent' }
            Write-Wv2Log 'EdgeCore 目录不存在，跳过'
        }
    }

    # 验证
    if (-not $WhatIf) {
        $state = Get-Wv2OptimizeState
        $changes.verified = $state.optimized
        if ($state.optimized) { Write-Wv2Log '封堵验证（WebView2 冻结组）：达标' 'ok' }
        else {
            Write-Wv2Log ('封堵验证（WebView2 冻结组）：仍有 ' + $state.pending.Count + ' 条未达标') 'warn'
            $state.pending | ForEach-Object { Write-Wv2Log ("  - " + $_) 'warn' }
        }
        if (-not $state.edgeBlocked) {
            Write-Wv2Log ('阻止 Edge 装回（可选组）仍有 ' + $state.pendingExtra.Count + ' 条') 'warn'
            $state.pendingExtra | ForEach-Object { Write-Wv2Log ("  - " + $_) 'warn' }
        }
        if ($state.hints -and $state.hints.Count -gt 0) {
            Write-Wv2Log ('建议（不影响达标）：' + $state.hints.Count + ' 条') 'warn'
            $state.hints | ForEach-Object { Write-Wv2Log ("  ~ " + $_) 'warn' }
        }
        if ($state.unknown.Count -gt 0) {
            Write-Wv2Log ('需提权才能判定 ' + $state.unknown.Count + ' 项') 'warn'
            $state.unknown | ForEach-Object { Write-Wv2Log ("  ? " + $_) 'warn' }
        }
    }

    # 非 -WhatIf 时上面已经算过一次 $state，直接复用（省一次全量探测：服务+任务+策略+ACL）
    if (-not $WhatIf) { return [pscustomobject]@{ changes = $changes; undo = @($undo); state = $state } }
    return [pscustomobject]@{ changes = $changes; undo = @($undo); state = (Get-Wv2OptimizeState) }
}

function Restore-Wv2UndoFile {
    param([Parameter(Mandatory)][string]$UndoPath, [switch]$WhatIf)
    $u = Read-Wv2Json -Path $UndoPath
    Write-Wv2Log ("还原优化项：{0}" -f $UndoPath) 'step'

    $uDirs = @(Get-Wv2Prop $u 'dirs' @())
    $uPolicies = @(Get-Wv2Prop $u 'policies' @())
    $uRegValues = @(Get-Wv2Prop $u 'regvalues' @())
    $uServices = @(Get-Wv2Prop $u 'services' @())

    foreach ($d in $uDirs) {
        if (-not $d.path) { continue }
        if (-not (Test-Path -LiteralPath $d.path)) { continue }
        if ($WhatIf) { Write-Wv2Log ("[计划] 恢复目录 ACL：$($d.path)") ; continue }
        Invoke-Wv2Icacls -Arguments @($d.path, '/remove:d', '*S-1-1-0') -IgnoreError | Out-Null
        Invoke-Wv2Icacls -Arguments @($d.path, '/inheritance:e') -IgnoreError | Out-Null
        Write-Wv2Log ("已恢复目录权限：$($d.path)") 'ok'
    }
    foreach ($p in $uPolicies) {
        if (-not $p.name) { continue }
        if ($WhatIf) { Write-Wv2Log ("[计划] 还原策略 {0} 视图 {1} {2}" -f $p.name, $p.view, $(if ($p.existed) { $p.value } else { '删除' })) ; continue }
        if ($p.existed) { Set-Wv2PolicyDword -View $p.view -Name $p.name -Value ([int]$p.value) | Out-Null }
        else {
            $paths = Get-Wv2PolicyPaths
            $kp = ($paths | Where-Object { $_.View -eq $p.view } | Select-Object -First 1).Key
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                [Microsoft.Win32.RegistryHive]::LocalMachine,
                $(if ($p.view -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }))
            $k = $base.OpenSubKey($kp, $true)
            if ($k) { try { $k.DeleteValue($p.name, $false) } finally { $k.Close() } }
            $base.Close()
            Write-Wv2Log ("已移除策略 {0} 视图 {1}" -f $p.name, $p.view) 'ok'
        }
    }
    foreach ($rv in $uRegValues) {
        if (-not $rv.key -or -not $rv.name) { continue }
        $rvView = if ($rv.PSObject.Properties['view'] -and $rv.view) { [string]$rv.view } else { '32' }
        if ($WhatIf) { Write-Wv2Log ("[计划] 还原注册表值 {0} 视图 {1}\{2} = {3}" -f $rv.name, $rvView, $rv.key, $(if ($rv.existed) { $rv.value } else { '删除' })) ; continue }
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
                [Microsoft.Win32.RegistryHive]::LocalMachine,
                $(if ($rvView -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }))
            $k = $base.OpenSubKey([string]$rv.key, $true)
            if ($k) {
                try {
                    if ($rv.existed) { $k.SetValue([string]$rv.name, [int]$rv.value, [Microsoft.Win32.RegistryValueKind]::DWord) }
                    else { $k.DeleteValue([string]$rv.name, $false) }
                } finally { $k.Close() }
                Write-Wv2Log ("已还原注册表值：视图 $rvView\$($rv.key)\$($rv.name)") 'ok'
            } else {
                Write-Wv2Log ("注册表键不存在，跳过：视图 $rvView\$($rv.key)") 'warn'
            }
            $base.Close()
        } catch { Write-Wv2Log ("还原注册表值失败：$($_.Exception.Message)") 'warn' }
    }

    foreach ($s in $uServices) {
        if (-not $s.name) { continue }
        $cur = Get-Service -Name $s.name -ErrorAction SilentlyContinue
        if ($WhatIf) { Write-Wv2Log ("[计划] 服务 {0} → {1}" -f $s.name, $s.startType) ; continue }
        if (-not $cur) {
            if ((Get-Wv2Prop $s 'deleted' $false) -and (Get-Wv2Prop $s 'imagePath' '')) {
                $startKind = switch ([string]$s.startType) { 'Automatic' { 'auto' } 'Manual' { 'demand' } default { 'demand' } }
                $out = & sc.exe create $s.name 'binPath=' ([string]$s.imagePath) 'start=' $startKind 2>&1
                if ($LASTEXITCODE -in 0, 1073) {
                    if ([string]$s.startType -eq 'Disabled') { & sc.exe config $s.name 'start=' 'disabled' *> $null }
                    Write-Wv2Log ("服务 {0} 已重建（{1}）" -f $s.name, $s.startType) 'ok'
                } else {
                    Write-Wv2Log ("重建服务 {0} 失败（{1}）：{2}" -f $s.name, $LASTEXITCODE, (($out | Out-String).Trim())) 'warn'
                }
                continue
            }
            Write-Wv2Log ("服务 {0} 已被删除且没有 ImagePath 记录，无法重建（重装 Edge/WebView2 会恢复）" -f $s.name) 'warn'
            continue
        }
        try { Set-Service -Name $s.name -StartupType $s.startType -ErrorAction Stop; Write-Wv2Log ("服务 {0} 启动类型恢复为 {1}" -f $s.name, $s.startType) 'ok' }
        catch { Write-Wv2Log ("恢复服务 {0} 失败：{1}" -f $s.name, $_.Exception.Message) 'warn' }
    }
    Write-Wv2Log '还原完成（计划任务与目录内容不自动重建）' 'ok'
}

function Get-Wv2UndoFiles {
    <#
      .SYNOPSIS
        列出撤销记录，按时间从新到旧。
      .DESCRIPTION
        卸载时要"还原到首次安装前的基线"，必须从最新往最早依次应用：
        只应用最近一份会把策略还原成"上次安装前"的状态（那时已经是 0 了），等于没还原。
    #>
    param([string]$UndoDir)
    if (-not $UndoDir) { $UndoDir = Join-Path $script:Wv2StateDir 'undo' }
    if (-not (Test-Path -LiteralPath $UndoDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $UndoDir -Filter '*.json' -File -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending)
}

function Undo-Wv2Optimize {
    param([string]$UndoPath, [switch]$All, [string]$UndoDir, [switch]$WhatIf)
    if ($All) {
        $files = @(Get-Wv2UndoFiles -UndoDir $UndoDir)
        if ($files.Count -eq 0) { Write-Wv2Log '没有撤销记录，跳过还原' 'warn'; return }
        Write-Wv2Log ("按倒序应用 {0} 份撤销记录（回到首次安装前的状态）" -f $files.Count) 'step'
        foreach ($f in $files) { Restore-Wv2UndoFile -UndoPath $f.FullName -WhatIf:$WhatIf }
        return
    }
    if (-not $UndoPath) { throw '需要 -UndoPath 或 -All' }
    Restore-Wv2UndoFile -UndoPath $UndoPath -WhatIf:$WhatIf
}
