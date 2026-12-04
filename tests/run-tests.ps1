#Requires -Version 5.1
<#
.SYNOPSIS
    webview2-lite 测试。A=静态/单元，B=构造级（假包，不碰真机），C=真实比对（有产物时才跑）。
.DESCRIPTION
    设计原则：不需要网络、不需要管理员、不碰真实 Program Files/HKLM；
    C 组只在 artifacts 与已安装目录都存在时执行。
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\run-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

# 测试期间把"状态目录"指到临时目录：否则会往真实 %ProgramData%\webview2-lite\logs 写测试日志
# （真机排查安装问题时会被这些噪音干扰）
$script:testStateDir = Join-Path $env:TEMP ('wv2test-state-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $script:testStateDir | Out-Null
$env:WV2_STATE_DIR = $script:testStateDir
$libDir = Join-Path $repoRoot 'build\lib'
. (Join-Path $libDir 'Common.ps1')
. (Join-Path $libDir 'Payload.ps1')
. (Join-Path $libDir 'Guard.ps1')
. (Join-Path $libDir 'Optimize.ps1')
. (Join-Path $libDir 'Install.ps1')
. (Join-Path $libDir 'Inbox.ps1')

Initialize-Wv2Log -Path (Join-Path $env:TEMP ('wv2lite-tests-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log'))

$script:Pass = 0
$script:Fail = 0
$script:Skipped = 0

function Test-Case { param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Pass++
        Write-Host ("  [PASS] " + $Name) -ForegroundColor Green
    } catch {
        $script:Fail++
        Write-Host ("  [FAIL] " + $Name + " → " + $_.Exception.Message) -ForegroundColor Red
    }
}
function Assert-True { param($Cond, [string]$Msg)
    if (-not $Cond) { throw ("断言失败：" + $Msg) }
}
function Assert-Equal { param($Expected, $Actual, [string]$Msg)
    if ("$Expected" -ne "$Actual") { throw ("断言失败：$Msg（期望 '$Expected'，实际 '$Actual'）") }
}
function Skip-Case { param([string]$Name, [string]$Why)
    $script:Skipped++
    Write-Host ("  [SKIP] " + $Name + "（" + $Why + "）") -ForegroundColor DarkYellow
}

Write-Host "`n=== A 静态 / 单元 ===" -ForegroundColor Cyan

Test-Case 'A1 保留清单：28 条、路径唯一、含版本化 manifest、实拷项正确' {
    $p = Get-Wv2Profile -Version '1.2.3.4'
    Assert-Equal 28 $p.fileCount 'fileCount'
    Assert-Equal 28 @($p.files).Count 'files.Count'
    $rels = @($p.files | ForEach-Object { $_.rel })
    Assert-Equal 28 @($rels | Select-Object -Unique).Count '路径唯一'
    Assert-True ($rels -contains '<ver>.manifest') '含 <ver>.manifest'
    $manifestEntries = @($p.files | Where-Object { $_.rel -eq '<ver>.manifest' })
    Assert-Equal '1.2.3.4.manifest' $manifestEntries[0].target 'manifest target 展开'
    $copy = @($p.files | Where-Object { $_.linkMode -eq 'copy' } | ForEach-Object { $_.rel })
    Assert-Equal 2 $copy.Count 'linkMode=copy 数量'
    Assert-True ($copy -contains 'msedgewebview2.exe') 'copy 含 msedgewebview2.exe'
    Assert-True ($copy -contains 'Locales\zh-TW.pak') 'copy 含 zh-TW.pak'
    foreach ($f in $p.files) {
        Assert-True ($f.size -gt 0) "$($f.rel) 大小应为正"
        Assert-True ($f.why -and $f.why.Length -gt 3) "$($f.rel) 应有说明"
    }
}

Test-Case 'A2 结果 JSON：字段齐备且能写读往返' {
    $r = New-Wv2Result -Action 'install' -Version '1.2.3.4'
    foreach ($k in 'schemaVersion', 'tool', 'action', 'status', 'version', 'previousVersion', 'installedPath',
                   'running', 'closed', 'optimize', 'harden', 'errors', 'undoPath', 'logPath', 'finishedAt') {
        Assert-True ($null -ne $r.PSObject.Properties[$k]) "缺字段 $k"
    }
    $tmp = Join-Path $env:TEMP ('wv2-result-' + [guid]::NewGuid().ToString('n') + '.json')
    Write-Wv2Json -Path $tmp -Object $r
    $back = Read-Wv2Json -Path $tmp
    Assert-Equal '1' $back.schemaVersion 'schemaVersion'
    Assert-Equal 'webview2-lite' $back.tool 'tool'
    Remove-Item -LiteralPath $tmp -Force
}

Test-Case 'A3 进程宿主链解析（合成父链，不起进程）' {
    $cache = @{
        10 = [pscustomobject]@{ ProcessId = 10; ParentProcessId = 20; Name = 'msedgewebview2.exe' }
        20 = [pscustomobject]@{ ProcessId = 20; ParentProcessId = 30; Name = 'msedgewebview2.exe' }
        30 = [pscustomobject]@{ ProcessId = 30; ParentProcessId = 40; Name = 'HostApp.exe' }
        40 = [pscustomobject]@{ ProcessId = 40; ParentProcessId = 0;  Name = 'explorer.exe' }
    }
    $o = Get-Wv2ProcessOwnerChain -ProcessId 10 -Cache $cache
    Assert-Equal 'HostApp.exe' $o.Name '应跳过中间的 msedgewebview2 取宿主'
    Assert-Equal 30 $o.Pid '宿主 PID'
    $o2 = Get-Wv2ProcessOwnerChain -ProcessId 30 -Cache $cache
    Assert-Equal 'HostApp.exe' $o2.Name '传入非 msedgewebview2 的 PID 时原样返回它自己'
}

Test-Case 'A15 [Code] 里的 GetDateTimeString 参数类型正确（传空串会 Type Mismatch）' {
    # 真机踩过：GetDateTimeString(format, DateSeparator, TimeSeparator) 后两个是 Char，
    # 传 '' 会在运行时报 "Runtime error: Type Mismatch"，而编译期完全不报错。
    $iss = Get-Content -LiteralPath (Join-Path $repoRoot 'build\installer\webview2-lite.iss') -Raw
    $calls = [regex]::Matches($iss, "GetDateTimeString\(([^)]*)\)")
    Assert-True ($calls.Count -gt 0) '至少有一处 GetDateTimeString 调用'
    foreach ($m in $calls) {
        $args = $m.Groups[1].Value
        Assert-True ($args -notmatch ",\s*''\s*\)") ('分隔符不能传空串：' + $m.Value)
    }
}

Test-Case 'A16 安装器：ssInstall 先清官方（/PURGE 默认开），卸载默认还原封堵' {
    $iss = Get-Content -LiteralPath (Join-Path $repoRoot 'build\installer\webview2-lite.iss') -Raw
    Assert-True ($iss -match "ParamBool\('PURGE',\s*True\)") '默认执行清理（/PURGE=0 才跳过）'
    Assert-True ($iss -match 'procedure RunPurgeOfficial') '有清理官方运行时过程'
    $body = $iss.Substring($iss.IndexOf('if CurStep = ssInstall then'))
    $purgeIdx = $body.IndexOf('RunPurgeOfficial;')
    Assert-True ($purgeIdx -ge 0) 'ssInstall 里调用清理'
    Assert-True ($purgeIdx -lt $body.IndexOf('EnsureProbe;')) '清理必须在探测之前（也就是铺文件之前）'

    # [Files] 必须有 purge 需要的临时条目，否则 ssInstall 阶段找不到脚本
    foreach ($n in 'wv2lite.ps1', 'build\lib\*.ps1', 'profiles\lite.json') {
        Assert-True ($iss -match [regex]::Escape($n)) ('[Files] 应含临时条目：' + $n)
    }
    Assert-True ($iss -match 'dontcopy') '临时条目要标 dontcopy'

    # 卸载：CLI 默认还原（-All），安装器不该再传 -UndoPath 只还原一份
    $cli = Get-Content -LiteralPath (Join-Path $repoRoot 'tools\wv2lite.ps1') -Raw
    Assert-True ($cli -match 'Undo-Wv2Optimize -All') '卸载默认按历史倒序还原'
    Assert-True ($cli -match '\[switch\]\$KeepBlocking') '提供 -KeepBlocking 保留封堵'
}

Test-Case 'A19 [Files] 里临时抽取条目必须排在载荷之前（固实压缩下抽取才不会卡）' {
    # 官方文档：solid compression 下 ExtractTemporaryFile 要先解压"它前面所有文件"
    $iss = Get-Content -LiteralPath (Join-Path $repoRoot 'build\installer\webview2-lite.iss') -Raw
    $files = $iss.Substring($iss.IndexOf('[Files]'))
    $files = $files.Substring(0, $files.IndexOf('[Code]'))
    $firstDontcopy = $files.IndexOf('dontcopy')
    $payload = $files.IndexOf('PayloadDir')
    Assert-True ($firstDontcopy -ge 0) '应有 dontcopy 临时条目'
    Assert-True ($payload -ge 0) '应有载荷条目'
    Assert-True ($firstDontcopy -lt $payload) '临时条目必须排在载荷之前（否则抽脚本要先把 187 MB 解完）'
}

Test-Case 'B22 硬链安全护栏：别名落在受保护目录时拒绝夺所有权' {
    # 硬链共享 MFT 记录（含属主/ACL）。删目录失败后我们原本会 takeown/icacls 重试，
    # 若目录里的文件有别名在 %SystemRoot% 等受保护位置，这么做会改写系统组件的权限。
    $t = Join-Path $env:TEMP ('wv2hl-' + [guid]::NewGuid().ToString('n').Substring(0, 6))
    try {
        $prot = Join-Path $t 'protected'
        $mine = Join-Path $t 'mine'
        New-Item -ItemType Directory -Force -Path $prot, $mine | Out-Null
        [IO.File]::WriteAllText((Join-Path $prot 'sys.dll'), 'x')
        try {
            # 用原生 cmdlet 建（失败会抛），失败说明该环境不支持硬链接 → 整个用例不适用
            New-Item -ItemType HardLink -Path (Join-Path $mine 'sys.dll') -Target (Join-Path $prot 'sys.dll') -ErrorAction Stop | Out-Null
        } catch {
            Write-Host ('    [跳过] 当前环境无法创建硬链接（' + $_.Exception.Message + '），B22 不适用') -ForegroundColor DarkGray
            return
        }

        # 先确认 fsutil 真能列出两条别名：否则"判安全"可能只是因为枚举失败（原用例会静默通过）
        $raw = @(& fsutil.exe hardlink list (Join-Path $mine 'sys.dll') 2>&1 | Where-Object { $_ })
        Assert-True ($raw.Count -ge 2) ('fsutil 应列出 >=2 条硬链接，实际 ' + $raw.Count + ' 条：' + ($raw -join ' | '))

        # 8.3 短名/长名混用必须仍能判出来（runner 的 $env:TEMP 是 RUNNER~1 形态）
        Assert-True ((Get-Wv2LongPath $prot) -ne '') 'Get-Wv2LongPath 不应返回空'
        Assert-True ((Get-Wv2LongPath $prot).Length -ge $prot.Length) '长名应不短于输入'

        $a = Test-Wv2HardLinkSafe -Path $mine -ProtectedPrefix $prot
        Assert-True (-not $a.Safe) ('别名在受保护前缀内时应判为不安全（Safe=' + $a.Safe +
            '；Reason=' + $a.Reason + '；枚举到的别名=' + (@($a.Aliases) -join ' | ') +
            '；fsutil 原文=' + ($raw -join ' | ') + '）')
        Assert-True ($a.Reason -ne '') '应给出原因'

        $b = Test-Wv2HardLinkSafe -Path $mine -ProtectedPrefix (Join-Path $t 'nowhere')
        Assert-True ($b.Safe) '没有别名落在受保护前缀时应判为安全'

        # 单链接文件永远安全
        [IO.File]::WriteAllText((Join-Path $mine 'solo.dll'), 'y')
        $c = Test-Wv2HardLinkSafe -Path (Join-Path $mine 'solo.dll') -ProtectedPrefix $prot
        Assert-True ($c.Safe) '单路径文件应判为安全'

        # 关键：待删目录本身常在 Program Files 下，它自己那条别名不能被判成"外部"（c50e620 的真 bug）
        $work = Join-Path $t 'work'
        New-Item -ItemType Directory -Force -Path $work | Out-Null
        [IO.File]::WriteAllText((Join-Path $work 'a.dll'), 'z')
        New-Item -ItemType HardLink -Path (Join-Path $work 'b.dll') -Target (Join-Path $work 'a.dll') -ErrorAction Stop | Out-Null
        $d = Test-Wv2HardLinkSafe -Path $work -ProtectedPrefix $t
        Assert-True ($d.Safe) '两个别名都在待删目录内时应判安全（不能自己判自己）'

        # 但目录内的文件有别名跑到外面、且外面属于受保护前缀 → 仍必须拦
        $outside = Join-Path $t 'outside'
        New-Item -ItemType Directory -Force -Path $outside | Out-Null
        New-Item -ItemType HardLink -Path (Join-Path $outside 'a.dll') -Target (Join-Path $work 'a.dll') -ErrorAction Stop | Out-Null
        $e = Test-Wv2HardLinkSafe -Path $work -ProtectedPrefix $t
        Assert-True (-not $e.Safe) '别名跑到受保护前缀下时必须拦'
    } finally {
        Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B23 inbox 报告：版本/组件目录/完整性/28 文件齐全（假 inbox，不碰真机）' {
    $t = Join-Path $env:TEMP ('wv2inbox-' + [guid]::NewGuid().ToString('n').Substring(0, 6))
    $oldInbox = $env:WV2_INBOX_ROOT; $oldSxs = $env:WV2_SXS_ROOT
    try {
        $inbox = Join-Path $t 'Microsoft-Edge-WebView'
        $sxs   = Join-Path $t 'WinSxS'
        New-Item -ItemType Directory -Force -Path $inbox, $sxs | Out-Null

        # 假 profile 的 28 个文件全部铺出来（含 <ver>.manifest 与大小写不同的相对路径）
        $prof = Get-Wv2Profile -Version '9.9.9.9'
        foreach ($f in $prof.files) {
            $rel = if ($f.rel -eq '<ver>.manifest') { '9.9.9.9.manifest' } else { $f.rel }
            $p = Join-Path $inbox $rel
            $dir = Split-Path -Parent $p
            if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            [IO.File]::WriteAllText($p, 'x')
        }
        # 假 WinSxS 组件目录（名字里放 OS 组件版本，不是 Edge 版本）
        $comp = Join-Path $sxs 'amd64_microsoft-edge-webview_31bf3856ad364e35_10.0.26100.9999_none_abcdef'
        New-Item -ItemType Directory -Force -Path $comp | Out-Null
        [IO.File]::WriteAllText((Join-Path $comp '9.9.9.9.manifest'), 'x')

        $env:WV2_INBOX_ROOT = $inbox
        $env:WV2_SXS_ROOT   = $sxs

        # 先用显式参数测解析器本身（纯函数，排除 env / 真机影响）
        $resolved = Resolve-Wv2InboxComponent -InboxRoot $inbox -Version '9.9.9.9' -ComponentRoot $sxs
        Assert-True ($resolved -and ([IO.Path]::GetFullPath($resolved) -eq [IO.Path]::GetFullPath($comp))) `
            ('解析器应返回假组件目录，实际：[' + $resolved + '] 期望：[' + $comp + ']')

        $info = Get-Wv2InboxInfo -SkipProbe
        Assert-Equal '9.9.9.9' $info.version 'version 应取自 <ver>.manifest 文件名'
        Assert-True ($info.componentDir -and ([IO.Path]::GetFullPath($info.componentDir) -eq [IO.Path]::GetFullPath($comp))) `
            ('应解析到承载该版本的 WinSxS 组件目录，实际：[' + $info.componentDir + '] 期望：[' + $comp + ']')
        Assert-True $info.complete '核心文件齐备时应视为完整'
    Assert-Equal 0 @($info.missingProfile).Count '28 个运行时文件应全部能在 inbox 里找到'
        Assert-True $info.ok 'SkipProbe 时应判为可用'

        # 缺一个核心文件 → 完整性 false 且给出原因
        Remove-Item -LiteralPath (Join-Path $inbox 'msedge.dll') -Force
        $bad = Get-Wv2InboxInfo -SkipProbe
        Assert-True (-not $bad.complete) '缺 msedge.dll 应判为不完整'
        Assert-True ($bad.reason -match '核心文件') '原因里应点名核心文件'
        Assert-True (-not $bad.ok) '不完整时 ok 必须为 false'
    } finally {
        $env:WV2_INBOX_ROOT = $oldInbox; $env:WV2_SXS_ROOT = $oldSxs
        Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B24 三合一：WhatIf 只出计划不落盘；未提权时返回 needs-admin' {
    $t = Join-Path $env:TEMP ('wv2inbox2-' + [guid]::NewGuid().ToString('n').Substring(0, 6))
    $oldInbox = $env:WV2_INBOX_ROOT; $oldSxs = $env:WV2_SXS_ROOT
    try {
        $inbox = Join-Path $t 'inbox'; $sxs = Join-Path $t 'WinSxS'; $inst = Join-Path $t 'app'
        New-Item -ItemType Directory -Force -Path $inbox, $sxs, $inst | Out-Null
        $prof = Get-Wv2Profile -Version '9.9.8.8'
        foreach ($f in $prof.files) {
            $rel = if ($f.rel -eq '<ver>.manifest') { '9.9.8.8.manifest' } else { $f.rel }
            $p = Join-Path $inbox $rel; $dir = Split-Path -Parent $p
            if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            [IO.File]::WriteAllText($p, 'x')
        }
        $comp = Join-Path $sxs 'amd64_microsoft-edge-webview_x_10.0.26100.8888_none_ff'
        New-Item -ItemType Directory -Force -Path $comp | Out-Null
        [IO.File]::WriteAllText((Join-Path $comp '9.9.8.8.manifest'), 'x')
        # 真实 WinSxS 组件目录里同样有这 28 个文件（建链源就是它），假目录也要铺一份
        foreach ($f in $prof.files) {
            $relC = if ($f.rel -eq '<ver>.manifest') { '9.9.8.8.manifest' } else { $f.rel }
            $cpC = Join-Path $comp $relC
            $parC = Split-Path -Parent $cpC
            if ($parC -and -not (Test-Path $parC)) { New-Item -ItemType Directory -Force -Path $parC | Out-Null }
            [IO.File]::WriteAllText($cpC, 'x')
        }
        $env:WV2_INBOX_ROOT = $inbox; $env:WV2_SXS_ROOT = $sxs

        # WhatIf：应给出 28 条计划、状态 planned、且不创建任何目录
        $plan = Install-Wv2InboxLinkedRuntime -Version '9.9.8.8' -InstallRoot $inst -SkipRegistry -WhatIf
        Assert-Equal 'planned' $plan.status 'WhatIf 应为 planned'
        Assert-Equal 28 @($plan.linked).Count '计划应覆盖 28 个文件'
        # 2026-12-01 回归：链接目标必须是 WinSxS 组件目录（不能指 System32 投影，否则 LCU 后混版）
        Assert-True (@($plan.linked | Where-Object { $_ -match '[<>]' }).Count -eq 0) '计划里的文件名不得含 <ver> 字面量'
        Assert-True (@($plan.linked | Where-Object { $_ -like '*manifest' }).Count -eq 1) '应有一个展开后的 <ver>.manifest'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $inst '9.9.8.8'))) 'WhatIf 不得创建目标目录'

        # 真跑：非管理员应返回 needs-admin（提权环境下则走 ok）
        $real = Install-Wv2InboxLinkedRuntime -Version '9.9.8.8' -InstallRoot $inst -SkipRegistry
        if (Test-Wv2Elevated) {
            Assert-Equal 'ok' $real.status '提权时应成功建立符号链接'
        Assert-Equal 28 @($real.linked).Count '应链接 28 个文件'
            $mk = Read-Wv2InboxMarker -InstallRoot $inst -Version '9.9.8.8'
            Assert-True ($mk -and $mk.mode -eq 'inbox-symlink') '应写下三合一标记文件'
        } else {
            Assert-Equal 'needs-admin' $real.status '未提权时必须明确返回 needs-admin'
            Assert-True $real.needsAdmin 'needsAdmin 标志应为 true'
        }

        # 源缺失 → missing-source
        # 建链源是组件目录（不是 System32 投影），所以从这个假组件目录里删才算真缺件
        Remove-Item -LiteralPath (Join-Path $comp 'resources.pak') -Force
        $miss = Install-Wv2InboxLinkedRuntime -Version '9.9.8.8' -InstallRoot $inst -SkipRegistry -WhatIf
        Assert-Equal 'missing-source' $miss.status '缺文件时应返回 missing-source'
        Assert-True (@($miss.missing) -contains 'resources.pak') 'missing 列表应含缺失项'
    } finally {
        $env:WV2_INBOX_ROOT = $oldInbox; $env:WV2_SXS_ROOT = $oldSxs
        Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'A20 本轮回归点：目录模式构建 / JSON 非 ASCII 转义 / 复选框不被重置 / 双视图判定' {
    # build.ps1：目录模式的源对象没有 Archive 属性，之前 StrictMode 下必崩
    $build = Get-Content -LiteralPath (Join-Path $repoRoot 'build\build.ps1') -Raw
    Assert-True ($build.Contains("Get-Wv2Prop `$src 'Archive'")) 'build.ps1 取 Archive 必须走 Get-Wv2Prop'

    # .iss：JSON 里非 ASCII 转 \uXXXX（SaveStringToFile 按 GBK 落盘）
    $iss = Get-Content -LiteralPath (Join-Path $repoRoot 'build\installer\webview2-lite.iss') -Raw
    Assert-True ($iss.Contains('Ord(C) > 126')) 'JSON 转义要处理非 ASCII'
    Assert-True ($iss.Contains("Format('%.4x'")) '用 Format 生成 uXXXX（Inno 没有 IntToHex）'
    Assert-True ($iss.Contains('ForceDirectories(ExtractFileDir(ResultPath))')) '成功路径写结果前要建父目录'

    # .iss：控件选中状态只在首次刷新时设置
    $opt = $iss.Substring($iss.IndexOf('procedure RefreshOptPage'))
    $opt = $opt.Substring(0, $opt.IndexOf('procedure InitializeWizard'))
    $syncIdx = $opt.IndexOf('if not OptSynced then')
    Assert-True ($syncIdx -ge 0) 'RefreshOptPage 应有 OptSynced 保护'
    foreach ($chk in 'ChkClose.Checked', 'ChkEdgeCore.Checked', 'ChkBlockEdge.Checked', 'ChkHarden.Checked', 'ChkLink.Checked') {
        $i = $opt.IndexOf($chk)
        Assert-True ($i -gt $syncIdx) ($chk + ' 必须在 OptSynced 保护块内（否则上一步/下一步会重置用户选择）')
    }

    # Optimize：DoNotUpdate 两个视图都要为 1
    $optps = Get-Content -LiteralPath (Join-Path $repoRoot 'build\lib\Optimize.ps1') -Raw
    Assert-True ($optps.Contains('blockBadViews')) 'DoNotUpdate 要按"两视图都达标"判定'
    # 该键是历史兼容项：缺失只能进 hints，不能再计入 pendingExtra（否则会把"没写成功"误报成封堵失败）
    Assert-True ($optps.Contains("hints.Add('DoNotUpdateToEdgeWithChromium 未设为 1")) 'DoNotUpdate 缺失应只进 hints'
    Assert-True (-not $optps.Contains("pendingEdge.Add('DoNotUpdateToEdgeWithChromium")) 'DoNotUpdate 不应再计入 pendingEdge'

    # Purge 要能跳过注册表（测试用）
    $inst = Get-Content -LiteralPath (Join-Path $repoRoot 'build\lib\Install.ps1') -Raw
    Assert-True ($inst.Contains('[switch]$SkipRegistry')) 'Invoke-Wv2PurgeOfficial 需要 -SkipRegistry'
    $tests = Get-Content -LiteralPath (Join-Path $repoRoot 'tests\run-tests.ps1') -Raw
    Assert-True ($tests.Contains('Invoke-Wv2PurgeOfficial -InstallRoot $root -Force -SkipRegistry')) 'B17 必须带 -SkipRegistry，否则会清真机注册表'
}

Test-Case 'A18 probe 端到端：七字段必须真的有值（漏赋值曾让安装器判定全失效）' {
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $out = Join-Path $env:TEMP ('wv2probe-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.ini')
    try {
        & $ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repoRoot 'tools\wv2probe.ps1') -Out $out *> $null
        Assert-True (Test-Path -LiteralPath $out) 'probe 应产出 INI'
        $kv = @{}
        foreach ($line in (Get-Content -LiteralPath $out -Encoding UTF8)) {
            if ($line -match '^([A-Za-z0-9_]+)=(.*)$') { $kv[$matches[1]] = $matches[2] }
        }
        foreach ($k in 'registered', 'installed', 'lastmode', 'lastversion', 'lastharden', 'lastedgecore', 'lastblockedge', 'elapsedMs') {
            Assert-True ($kv.ContainsKey($k)) ('probe 输出缺少字段：' + $k)
        }
        $app = 'C:\Program Files (x86)\Microsoft\EdgeWebView\Application'
        if ((Test-Path -LiteralPath $app) -and @(Get-ChildItem $app -Directory -ErrorAction SilentlyContinue).Count -gt 0) {
            Assert-True ($kv['installed'] -ne '') '装了运行时，installed 不能为空'
            Assert-True ($kv['registered'] -ne '') '装了运行时，registered 不能为空'
        }
    } finally {
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'A17 清理官方：参数写法/成功码/占用保护/按用户安装都覆盖（对齐社区实现）' {
    $inst = Get-Content -LiteralPath (Join-Path $repoRoot 'build\lib\Install.ps1') -Raw
    # 两种产品名写法现实中都在用（--msedgewebview2 与 --msedgewebview），必须都试
    Assert-True ($inst -match '--msedgewebview2') '应尝试 --msedgewebview2'
    Assert-True ($inst -match '--msedgewebview\b') '应回退尝试 --msedgewebview'
    Assert-True ($inst -match '--force-uninstall') '应带 --force-uninstall'
    Assert-True ($inst -match '3010') '成功码要接受 3010（需重启）'
    Assert-True ($inst -match 'Restart Manager') '要说明 --force-uninstall 的 Restart Manager 风险'
    Assert-True ($inst -match 'skipped-inuse') '有程序在用时默认跳过'
    Assert-True ($inst -match 'LOCALAPPDATA') '要覆盖按用户安装位置'
    Assert-True ($inst -match 'CurrentUser') '注册表要覆盖 HKCU'
}

Test-Case 'A5 安装器脚本：注册"程序和功能"卸载项、兼容原版 /UPDATE 与 /EDGECORE 参数' {
    $iss = Get-Content -LiteralPath (Join-Path $repoRoot 'build\installer\webview2-lite.iss') -Raw
    Assert-True ($iss -match '(?m)^AppId=\{\{') 'AppId 固定（卸载项身份）'
    Assert-True ($iss -match '(?m)^UninstallDisplayName=') 'UninstallDisplayName 存在'
    # 2026-12-04：卸载不再用 [UninstallRun]（Inno 不检退出码 → 假成功），改由 InitializeUninstall 亲自跑并校验
    Assert-True ($iss -notmatch '(?m)^\[UninstallRun\]') '不得再用 [UninstallRun]（无法检查退出码）'
    Assert-True ($iss -match 'function InitializeUninstall\(\): Boolean;') '有 InitializeUninstall'
    Assert-True ($iss -match 'Result := False;[^\r\n]*中止卸载') '失败时返回 False 中止卸载'
    Assert-True ($iss -match 'Code = 42') '区分"文件被占用"（42）'
    Assert-True ($iss -match 'UninstallSilent') '静默卸载走开关、不弹窗体'
    Assert-True ($iss -notmatch 'CreateUninstallRegKey=no') '不得关闭卸载项注册'
    Assert-True ($iss -notmatch 'Uninstallable=no') '不得标记为不可卸载'
    Assert-True ($iss -match "Param\('UPDATE'") '支持 /UPDATE= 别名（与作者包一致）'
    Assert-True ($iss -match "raw = '1'") '/EDGECORE=1|0 别名'
    Assert-True ($iss -match 'DetEdge = 1') '检测原版 Edge 的取舍分支'
}

Test-Case 'A6 安装流程：清按用户残留、记住上次选项' {
    $inst = Get-Content -LiteralPath (Join-Path $repoRoot 'build\lib\Install.ps1') -Raw
    $cli = Get-Content -LiteralPath (Join-Path $repoRoot 'tools\wv2lite.ps1') -Raw
    Assert-True ($inst -match 'function Remove-Wv2PerUserLeftovers') '有按用户残留清理函数'
    Assert-True ($inst -match 'function Write-Wv2LastOptions') '有"记住上次选项"函数'
    Assert-True ($cli -match 'Remove-Wv2PerUserLeftovers') '安装流程调用清理'
    Assert-True ($cli -match 'Write-Wv2LastOptions') '安装成功后写入 last-options'
}

Test-Case 'A7 安装器界面为中文（自带社区译文，非英文默认）' {
    $iss = Get-Content -LiteralPath (Join-Path $repoRoot 'build\installer\webview2-lite.iss') -Raw
    Assert-True ($iss -match '(?m)^\[Languages\]') '应有 [Languages] 段'
    Assert-True ($iss -match 'ChineseSimplified\.isl') '应引用中文译文'
    Assert-True ($iss -match 'MessagesFile:\s*"\{#RepoRoot\}[^"]*ChineseSimplified\.isl"') 'MessagesFile 必须指向自带中文译文（注释里提到 Default.isl 不算）'
    $isl = Join-Path $repoRoot 'build\installer\lang\ChineseSimplified.isl'
    Assert-True (Test-Path -LiteralPath $isl) '中文译文文件应在仓库里（CI 也要能编）'
    $text = Get-Content -LiteralPath $isl -Raw -Encoding UTF8
    Assert-True ($text -match 'LanguageName=.*简体中文') 'LanguageName 应为简体中文'
    $keys = @([regex]::Matches($text, '(?m)^([A-Za-z][A-Za-z0-9_]*)\s*=') | ForEach-Object { $_.Groups[1].Value })
    Assert-True ($keys.Count -ge 250) ("译文条目应≥250（实际 {0}）" -f $keys.Count)
}

Test-Case 'A9 装机脚本必须能在 Windows PowerShell 5.1 下解析（UTF-8 BOM 陷阱）' {
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $ps51)) { throw '找不到 Windows PowerShell 5.1（Windows 上不应缺失）' }
    $checker = Join-Path $repoRoot 'tests\check-ps51.ps1'
    $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $checker -Root $repoRoot 2>&1
    $code = $LASTEXITCODE
    $badLines = @($out | Where-Object { $_ -match "`t(ERR|MISSING)" })
    Assert-Equal 0 $code ('5.1 解析失败：' + ($badLines -join ' | '))
    Assert-Equal 0 $badLines.Count '不应有解析失败的文件'
}

Test-Case 'A10 每个 .ps1 必须是 UTF-8 BOM（否则 5.1 按 ANSI 读中文会崩）' {
    $files = @('build\build.ps1','tools\wv2lite.ps1','tools\wv2probe.ps1','tests\run-tests.ps1','tests\check-ps51.ps1','tests\make-fixture.ps1') +
             @(Get-ChildItem (Join-Path $repoRoot 'build\lib') -Filter '*.ps1' | ForEach-Object { 'build\lib\' + $_.Name })
    foreach ($f in $files) {
        $abs = Join-Path $repoRoot $f
        $b = [IO.File]::ReadAllBytes($abs)[0..2]
        Assert-True ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) "$f 缺少 UTF-8 BOM"
    }
}

Test-Case 'A11 相对路径：8.3 短名根下也要给对（CI 上踩过 x64\ 错位）' {
    $dir = Join-Path $env:TEMP ('wv2short-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    $sub = Join-Path $dir 'sub'
    New-Item -ItemType Directory -Force -Path $sub | Out-Null
    $file = Join-Path $sub 'a.dll'
    [IO.File]::WriteAllBytes($file, [byte[]](1..8))
    try {
        $rel = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Name)
        Assert-Equal 1 $rel.Count '应只列出一个文件'
        Assert-Equal 'sub\a.dll' $rel[0] '相对路径应由 provider 给出'
        $short = "$(& cmd.exe /c "for %I in (`"$dir`") do @echo %~sI" 2>$null | Select-Object -First 1)".Trim()
        if ($short -and (Test-Path -LiteralPath $short) -and $short -ne $dir) {
            $rel2 = @(Get-ChildItem -LiteralPath $short -Recurse -File -Name)
            Assert-Equal 'sub\a.dll' $rel2[0] '短名根下相对路径仍应正确'
        }
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'A13 已装布局下也能找到保留清单（litesetup\lib + litesetup\profiles）' {
    # 安装器把 libs 铺到 {app}\litesetup\lib、清单铺到 {app}\litesetup\profiles；
    # 之前只认仓库布局，导致装完后"自动联动"第一步就报"找不到保留清单"
    $t = Join-Path $env:TEMP ('wv2layout-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        New-Item -ItemType Directory -Force -Path (Join-Path $t 'litesetup\lib'), (Join-Path $t 'litesetup\profiles') | Out-Null
        Copy-Item (Join-Path $repoRoot 'build\lib\Common.ps1') (Join-Path $t 'litesetup\lib\Common.ps1') -Force
        Copy-Item (Join-Path $repoRoot 'build\profiles\lite.json') (Join-Path $t 'litesetup\profiles\lite.json') -Force

        $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $script = @"
. '$t\litesetup\lib\Common.ps1'
`$p = Get-Wv2Profile -Version '158.0.4370.45'
'COUNT=' + `$p.files.Count
"@
        $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -Command $script 2>&1
        $line = @($out | Where-Object { $_ -like 'COUNT=*' })
        Assert-True ($line.Count -eq 1) ('应能读到清单；实际输出：' + (($out | Select-Object -Last 4) -join ' / '))
    Assert-Equal 'COUNT=28' $line[0] '清单应有 28 条'
    } finally {
        Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'A12 CLI 在 Windows PowerShell 5.1 下能真正跑起来（端到端冒烟：Status）' {
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $ps51)) { throw '找不到 Windows PowerShell 5.1' }
    $cli = Join-Path $repoRoot 'tools\wv2lite.ps1'
    $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $cli -Action Status 2>&1
    $code = $LASTEXITCODE
    Assert-Equal 0 $code ('Status 在 5.1 下应成功；输出尾部：' + (($out | Select-Object -Last 6) -join ' / '))
}

Write-Host "`n=== B 构造级（假包，不碰真机） ===" -ForegroundColor Cyan

$fixtureRoot = Join-Path $env:TEMP ('wv2-fixture-' + [guid]::NewGuid().ToString('n'))
$fixtureVer = '9.9.9.9'

Test-Case 'B13 清理官方：状态分类合理，-WhatIf 不动磁盘' {
    # 状态取决于机器：干净机 absent；装过我们的 skipped-self；
    # 有官方运行时（GitHub runner 自带 Evergreen）则 purged/skipped-inuse —— 都算合理分类
    $r = Invoke-Wv2PurgeOfficial -WhatIf
    Assert-True (@('absent', 'skipped-self', 'purged', 'skipped-inuse') -contains $r.status) ('状态不合理：' + $r.status)
    if ($r.status -eq 'skipped-self') { Assert-True ($null -eq $r.method -or $r.method -eq '') '自我保护时不应有动作' }
    if ($r.status -eq 'purged') { Assert-True (@('official-uninstaller', 'manual') -contains $r.method) ('purged 应给出方式，实际：' + $r.method) }
}

Test-Case 'B14 清理官方：发现官方卸载器时走 official-uninstaller，且 -WhatIf 不动磁盘' {
    $root = Join-Path $env:TEMP ('wv2purge-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $ver = Join-Path $root '999.0.0.1'
        $installer = Join-Path $ver 'Installer'
        New-Item -ItemType Directory -Force -Path $installer | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $installer 'setup.exe'), [byte[]](1..64))
        [IO.File]::WriteAllBytes((Join-Path $ver 'msedge.dll'), [byte[]](1..64))

        $r = Invoke-Wv2PurgeOfficial -InstallRoot $root -Force -WhatIf
        Assert-Equal 'purged' $r.status '应判定为"有官方运行时"'
        Assert-Equal 'official-uninstaller' $r.method '应优先用官方卸载器'
        Assert-True (Test-Path -LiteralPath (Join-Path $installer 'setup.exe')) '-WhatIf 不能真删'
        Assert-True (Test-Path -LiteralPath (Join-Path $ver 'msedge.dll')) '-WhatIf 不能真删'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B15 撤销记录按时间倒序；-All 能一路还原到最早一份' {
    $dir = Join-Path $env:TEMP ('wv2undo-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $old = Join-Path $dir 'undo-old.json'
        $new = Join-Path $dir 'undo-new.json'
        foreach ($pair in @(@{ p = $old; name = 'UpdateDefault'; v = '1' }, @{ p = $new; name = 'UpdateDefault'; v = '0' })) {
            $obj = [pscustomobject]@{
                schemaVersion = 1
                services = @(); tasks = @(); dirs = @(); regvalues = @()
                policies = @([pscustomobject]@{ view = '64'; name = $pair.name; existed = $true; value = [int]$pair.v })
            }
            Write-Wv2Json -Path $pair.p -Object $obj
        }
        (Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddMinutes(-10)
        (Get-Item -LiteralPath $new).LastWriteTime = (Get-Date)

        $files = @(Get-Wv2UndoFiles -UndoDir $dir)
        Assert-Equal 2 $files.Count '应列出两份'
        Assert-Equal 'undo-new.json' $files[0].Name '第一份应是最新的'

        # -All 在 WhatIf 下只打计划，不应抛异常
        Undo-Wv2Optimize -All -UndoDir $dir -WhatIf
        Assert-True $true '应能走完（不抛异常）'
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B17 清理官方：没有卸载器时走手动清理且不崩（定长数组 .Add 曾在此炸）' {
    $root = Join-Path $env:TEMP ('wv2purge2-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $ver = Join-Path $root '999.0.0.2'
        New-Item -ItemType Directory -Force -Path $ver | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $ver 'msedge.dll'), [byte[]](1..32))
        $r = Invoke-Wv2PurgeOfficial -InstallRoot $root -Force -SkipRegistry   # 真跑手动清理，但不许碰真机注册表
        Assert-True (@('purged', 'skipped-inuse', 'failed') -contains $r.status) ('实际：' + $r.status)
        Assert-Equal 'manual' $r.method '没有 setup.exe 时应走手动清理'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $ver 'msedge.dll'))) '版本目录应被删除'
        Assert-True (@($r.removedDirs).Count -ge 1) 'removedDirs 应记录（能记录说明 ArrayList 没炸）'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B18 还原兼容老版 undo（缺 imagePath / regvalues 也不崩）' {
    $f = Join-Path $env:TEMP ('undo-old-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.json')
    try {
        $obj = [pscustomobject]@{
            schemaVersion = 1
            tasks    = @()
            dirs     = @()
            services = @([pscustomobject]@{ name = 'edgeupdate'; existed = $true; startType = 'Manual'; deleted = $true })
            policies = @([pscustomobject]@{ view = '64'; name = 'UpdateDefault'; existed = $false })
        }
        Write-Wv2Json -Path $f -Object $obj
        Undo-Wv2Optimize -UndoPath $f -WhatIf
        Assert-True $true '老 schema 不应抛异常（StrictMode 下取缺失属性会崩）'
    } finally {
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B19 CLI Install -WhatIf 正常返回且带 removedVersions（漏属性曾崩成退出码 2）' {
    $root = Join-Path $env:TEMP ('wv2inst-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $stage = Join-Path $root 'stage'
        New-Item -ItemType Directory -Force -Path $stage | Out-Null
        $profile = Get-Wv2Profile -Version $fixtureVer
        foreach ($f in $profile.files) {
            $d = Join-Path $stage $f.target
            $dd = Split-Path -Parent $d
            if (-not (Test-Path -LiteralPath $dd)) { New-Item -ItemType Directory -Force -Path $dd | Out-Null }
            [IO.File]::WriteAllBytes($d, [byte[]](1..8))
        }
        $json = Join-Path $root 'r.json'
        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Install -StageDir $stage -Version $fixtureVer `
            -InstallRoot (Join-Path $root 'app') -SkipOptimize -SkipRegistry -AllowRunning -WhatIf -Result $json -Quiet *> $null
        Assert-Equal 0 $LASTEXITCODE 'WhatIf 安装应成功'
        $r = Read-Wv2Json -Path $json
        Assert-True ($null -ne $r.PSObject.Properties['removedVersions']) '结果 JSON 必须有 removedVersions'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B25 宿主缓存清理：只删白名单缓存，登录态/本地库一律不动' {
    # 红线（2026-12-04）：绝不整目录删 EBWebView —— Cookie/登录态/Local Storage/IndexedDB/Network
    # 都在 Default\ 下，删了等于把各宿主程序的登录全废掉。
    $fake = Join-Path $script:testStateDir 'fakelocal'
    New-Item -ItemType Directory -Force -Path $fake | Out-Null

    $defaults = @('Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'GrShaderCache', 'ShaderCache',
                  'Cookies', 'Login Data', 'Web Data', 'Preferences',
                  'Local Storage\leveldb', 'IndexedDB\https_x', 'Network', 'Session Storage')
    foreach ($hostName in 'HostA', 'HostB') {
        foreach ($d in $defaults) {
            $p = Join-Path $fake ("$hostName\EBWebView\Default\" + $d)
            New-Item -ItemType Directory -Force -Path $p | Out-Null
            if ($d -notmatch 'Cache|Code Cache|ShaderCache') { continue }
            [IO.File]::WriteAllText((Join-Path $p 'data_0'), ('x' * 64))
        }
        $sr = Join-Path $fake ("$hostName\EBWebView\ShaderCache")
        New-Item -ItemType Directory -Force -Path $sr | Out-Null
        [IO.File]::WriteAllText((Join-Path $sr 'shader.bin'), ('y' * 32))
    }

    # 1) WhatIf：只报数，一个都不删
    $plan = Clear-Wv2HostCaches -LocalAppData $fake -WhatIf
    Assert-True ($plan.removedCount -gt 0) ('WhatIf 应报出可清理项（实际 ' + $plan.removedCount + '）')
    Assert-True (Test-Path -LiteralPath (Join-Path $fake 'HostA\EBWebView\Default\Cache')) 'WhatIf 不得真删'
    Assert-True ($plan.freedBytes -gt 0) ('WhatIf 应算出可释放字节（实际 ' + $plan.freedBytes + '）')

    # 2) 真删：缓存目录消失，敏感目录与文件全部健在
    $real = Clear-Wv2HostCaches -LocalAppData $fake
    foreach ($h in 'HostA', 'HostB') {
        $ev = Join-Path $fake "$h\EBWebView"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $ev 'Default\Cache')))      ($h + ' 的 Cache 应被删')
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $ev 'Default\Code Cache'))) ($h + ' 的 Code Cache 应被删')
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $ev 'Default\GPUCache')))   ($h + ' 的 GPUCache 应被删')
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $ev 'ShaderCache')))        ($h + ' 的根级 ShaderCache 应被删')
        # 红线：以下一个都不能少
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default'))                  ($h + ' 的 Default 目录本身必须还在')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\Cookies'))          ($h + ' 的 Cookies 绝不能被删')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\Login Data'))       ($h + ' 的 Login Data 绝不能被删')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\Web Data'))         ($h + ' 的 Web Data 绝不能被删')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\Preferences'))      ($h + ' 的 Preferences 绝不能被删')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\Local Storage\leveldb')) ($h + ' 的 Local Storage 绝不能被删')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\IndexedDB\https_x'))     ($h + ' 的 IndexedDB 绝不能被删')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\Network'))          ($h + ' 的 Network 绝不能被删')
        Assert-True (Test-Path -LiteralPath (Join-Path $ev 'Default\Session Storage'))  ($h + ' 的 Session Storage 绝不能被删')
    }
    Assert-True (@($real.hosts).Count -ge 2) ('应识别到 2 个宿主（实际 ' + @($real.hosts).Count + '）')

    # 3) 白名单本身不含任何敏感目录名（防以后手滑加进去）
    $targets = Get-Wv2HostCacheTargets
    foreach ($bad in 'Cookies', 'Login Data', 'Web Data', 'Local Storage', 'IndexedDB', 'Network',
                     'Session Storage', 'Preferences', 'blob_storage', 'CacheStorage') {
        Assert-True (@($targets | Where-Object { $_ -like ('*' + $bad + '*') }).Count -eq 0) ('白名单不得包含 ' + $bad)
    }

    # 4) 空目录 / 不存在的 LOCALAPPDATA 不报错
    $none = Clear-Wv2HostCaches -LocalAppData (Join-Path $script:testStateDir 'nope-not-exist')
    Assert-Equal 0 $none.removedCount '不存在的路径应返回 0 项'
}

Test-Case 'B26 卸载状态机：删干净报 ok、有占用报 partial（对应退出码 42）' {
    # 这是"假成功"的根：以前安装器不看退出码，partial 也会被当成卸载完成。
    # 现在 partial 会映射成 42 → 安装器中止卸载并提示。
    $root = Join-Path $script:testStateDir 'uninstall-root'
    $v1 = Join-Path $root '9.9.9.1'
    $v2 = Join-Path $root '9.9.9.2'
    New-Item -ItemType Directory -Force -Path $v1, $v2 | Out-Null
    [IO.File]::WriteAllText((Join-Path $v1 'msedge.dll'), 'x')
    $locked = Join-Path $v2 'msedge.dll'
    [IO.File]::WriteAllText($locked, 'y')

    # 独占打开 v2 的文件：Windows 会拒绝删除该目录
    $fs = [IO.File]::Open($locked, 'Open', 'Read', 'None')
    try {
        $r = Uninstall-Wv2Runtime -InstallRoot $root -SkipRegistry
        Assert-Equal 'partial' ([string]$r.status) '删不干净时必须报 partial（不能报 ok）'
        Assert-Equal 1 @($r.failedDirs).Count 'failedDirs 应有 1 项'
        Assert-Equal 1 @($r.removedDirs).Count 'removedDirs 应有 1 项'
        Assert-True (Test-Path -LiteralPath $v2) '被占用的目录应仍在'
        Assert-True (-not (Test-Path -LiteralPath $v1)) '未被占用的目录应已删除'
        Assert-True (@($r.errors).Count -gt 0) 'partial 必须带 errors 说明'
    } finally {
        $fs.Dispose()
    }

    # 释放后再删一次：应转为 ok，且不再有残留
    $r2 = Uninstall-Wv2Runtime -InstallRoot $root -SkipRegistry
    Assert-Equal 'ok' ([string]$r2.status) '占用解除后应报 ok'
    Assert-Equal 0 @($r2.failedDirs).Count '第二次不应再有失败项'
    Assert-True (-not (Test-Path -LiteralPath $v2)) '第二次应删掉残留目录'

    # 空目录：不应抛异常；status 取决于本机是否还注册着运行时（有注册 → ok，无 → up-to-date）
    $empty = Join-Path $script:testStateDir 'uninstall-empty'
    New-Item -ItemType Directory -Force -Path $empty | Out-Null
    $r3 = Uninstall-Wv2Runtime -InstallRoot $empty -SkipRegistry
    Assert-True (@('ok', 'up-to-date') -contains [string]$r3.status) ('空目录应正常返回（实际 ' + $r3.status + '）')
    Assert-Equal 0 @($r3.failedDirs).Count '空目录不应有失败项'
}

Test-Case 'B20 undo 分类互斥：DoNotUpdate 只算 regvalues，不算 policies' {
    $cli = Get-Content -LiteralPath (Join-Path $repoRoot 'tools\wv2lite.ps1') -Raw
    Assert-True ($cli.Contains("-and -not (Has-Prop `$_ 'key')")) 'policies 过滤要排除带 key 的 regvalue 条目'
}

Test-Case 'B21 last-options 中文路径往返不损坏（ASCIIEncoding 会写成 ???）' {
    $cn = Join-Path $env:TEMP '便携测试'
    New-Item -ItemType Directory -Force -Path $cn | Out-Null
    try {
        Write-Wv2LastOptions -Mode 'delete' -Harden $true -EdgeCore 'skip' -BlockEdge $true -Version '1.2.3.4' -EdgeRoot $cn
        $ini = Join-Path $script:Wv2StateDir 'last-options.ini'
        Assert-True (Test-Path -LiteralPath $ini) 'last-options.ini 应生成'
        $txt = Get-Content -LiteralPath $ini -Raw -Encoding UTF8
        Assert-True ($txt -match [regex]::Escape($cn)) ('中文 EdgeRoot 应原样保留；实际：' + $txt.Trim())
        Assert-True ($txt -notmatch '\?\?\?') '不应出现 ???'
    } finally {
        Remove-Item -LiteralPath $cn -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B1 用假 Edge 载荷构造 zip → 取 28 文件 → 报告与校验和齐备' {
    New-Item -ItemType Directory -Force -Path $fixtureRoot | Out-Null
    $profile = Get-Wv2Profile -Version $fixtureVer
    $stageSrc = Join-Path $fixtureRoot ('Edge_Portable\Edge\' + $fixtureVer)
    New-Item -ItemType Directory -Force -Path $stageSrc | Out-Null
    foreach ($f in $profile.files) {
        $dst = Join-Path $stageSrc $f.target
        $d = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
        $bytes = New-Object byte[] ([Math]::Max(16, [int]([Math]::Min(2048, $f.size))))
        [void][Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        [IO.File]::WriteAllBytes($dst, $bytes)
    }
    $zipPath = Join-Path $fixtureRoot 'fixture.zip'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $fixtureRoot 'Edge_Portable'), $zipPath)

    $outDir = Join-Path $fixtureRoot 'artifacts'
    $buildOut = & (Join-Path $repoRoot 'build\build.ps1') -Action BuildOnly -SourcePath $zipPath -Version $fixtureVer -OutDir $outDir -WithHash *>&1
    $buildCode = $LASTEXITCODE
    Assert-Equal 0 $buildCode ('build.ps1 退出码；输出尾部：' + (($buildOut | Select-Object -Last 8) -join ' / '))

    $stage = Join-Path $outDir ($fixtureVer + '\WebView2Lite-' + $fixtureVer + '-x64')
    Assert-True (Test-Path -LiteralPath $stage) '载荷目录应生成'
    $files = @(Get-ChildItem -LiteralPath $stage -Recurse -File)
        Assert-Equal 28 $files.Count '载荷文件数'
    Assert-True (Test-Path -LiteralPath (Join-Path $outDir ($fixtureVer + '\build-report.json'))) '应有 build-report.json'
    Assert-True (Test-Path -LiteralPath (Join-Path $outDir ($fixtureVer + '\SHA256SUMS.txt'))) '应有 SHA256SUMS.txt'
    $report = Read-Wv2Json -Path (Join-Path $outDir ($fixtureVer + '\build-report.json'))
    Assert-Equal $fixtureVer $report.version '报告版本'
        Assert-Equal 28 $report.fileCount '报告文件数'

    # 与"安装目录"比对：同一份 → 应判 Identical
    $cmp = Compare-Wv2PayloadWithInstall -Dir $stage -CompareDir $stage
    Assert-True $cmp.Identical '自比对应为 Identical'
        Assert-Equal 28 $cmp.Same '自比对应 28 个一致'
}

Test-Case 'B2 缺件时必须硬失败（不产出半成品）' {
    $brokenRoot = Join-Path $fixtureRoot 'broken'
    $srcVer = Join-Path $brokenRoot ('Edge_Portable\Edge\' + $fixtureVer)
    New-Item -ItemType Directory -Force -Path $srcVer | Out-Null
    Copy-Item -Path ((Join-Path $fixtureRoot ('Edge_Portable\Edge\' + $fixtureVer)) + '\*') -Destination $srcVer -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $srcVer 'msedge.dll') -Force
    $zipBroken = Join-Path $fixtureRoot 'broken.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $brokenRoot 'Edge_Portable'), $zipBroken)
    $outDir2 = Join-Path $fixtureRoot 'artifacts2'
    $brokenOut = & (Join-Path $repoRoot 'build\build.ps1') -Action BuildOnly -SourcePath $zipBroken -Version $fixtureVer -OutDir $outDir2 *>&1
    $brokenCode = $LASTEXITCODE
    Assert-True ($brokenCode -ne 0) ('缺件时退出码应非 0；输出尾部：' + (($brokenOut | Select-Object -Last 8) -join ' / '))
    $stage2 = Join-Path $outDir2 ($fixtureVer + '\WebView2Lite-' + $fixtureVer + '-x64')
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $outDir2 ($fixtureVer + '\build-report.json')))) '缺件不应产出报告'
}

Test-Case 'B3 封堵探测：结构完整，-WhatIf 不改变系统状态' {
    $before = @{}
    foreach ($v in '64', '32') {
        foreach ($n in 'AutoUpdateCheckPeriodMinutes', 'UpdateDefault') {
            $before["$v/$n"] = Get-Wv2PolicyValue -View $v -Name $n
        }
    }
    $state = Get-Wv2OptimizeState
    Assert-True ($null -ne $state.services) 'state.services'
    Assert-Equal 2 @($state.services).Count '两个服务项'
    Assert-True (@($state.dirs).Count -ge 2) '至少两个 EdgeUpdate 目录候选'
    Assert-True ($null -ne $state.pending) 'state.pending'
    $r = Invoke-Wv2Optimize -Mode disable -Harden -BlockEdge -EdgeCoreAuto -WhatIf
    Assert-True ($null -ne $r.changes) 'changes'
    foreach ($v in '64', '32') {
        foreach ($n in 'AutoUpdateCheckPeriodMinutes', 'UpdateDefault') {
            $now = Get-Wv2PolicyValue -View $v -Name $n
            Assert-Equal $before["$v/$n"] $now "WhatIf 后 $v/$n 不应变化"
        }
    }
    Assert-True (@($r.undo).Count -ge 0) 'undo 可空但应存在'
}

Test-Case 'B4 卸载记录结构（undo）能写读' {
    $tmp = Join-Path $env:TEMP ('wv2-undo-' + [guid]::NewGuid().ToString('n') + '.json')
    $obj = [pscustomobject]@{
        schemaVersion = 1
        createdAt     = (Get-Date).ToString('o')
        services      = @([pscustomobject]@{ name = 'edgeupdate'; existed = $true; startType = 'Manual'; deleted = $false })
        tasks         = @()
        policies      = @([pscustomobject]@{ view = '64'; name = 'UpdateDefault'; existed = $false; value = $null })
        dirs          = @([pscustomobject]@{ path = 'C:\Program Files\Microsoft\EdgeUpdate'; existed = $true; hadEntries = 0 })
        regvalues     = @()
    }
    Write-Wv2Json -Path $tmp -Object $obj
    $back = Read-Wv2Json -Path $tmp
    Assert-Equal 'edgeupdate' $back.services[0].name '服务名'
    Assert-Equal 'C:\Program Files\Microsoft\EdgeUpdate' $back.dirs[0].path '目录'
    Remove-Item -LiteralPath $tmp -Force
}

Test-Case 'A8 运行中汇总：宿主 PID 必须解析出来（优雅关闭靠它，不能用 webview 自己的 pid）' {
    $sum = Get-Wv2RunningSummary
    Assert-True ($null -ne $sum.items) 'items 应存在'
    if ($sum.total -eq 0) {
        Write-Host '    （本机当前没有 WebView2 进程，仅校验结构）' -ForegroundColor DarkGray
    } else {
        $hostPids = @($sum.processes | ForEach-Object { $_.hostPid } | Where-Object { $_ } | Sort-Object -Unique)
        Assert-True ($hostPids.Count -ge 1) '至少应解析出一个宿主 PID'
        $webviewPids = @($sum.processes | ForEach-Object { $_.pid })
        foreach ($hp in $hostPids) { Assert-True ($webviewPids -notcontains $hp) '宿主 PID 不应等于任何 webview 进程 PID' }
        foreach ($it in $sum.items) { Assert-True ($it.count -ge 1) '每组至少 1 个进程' }
    }
}

Test-Case 'B7 旧版本清理：只留最近 KeepOld 个（临时目录）' {
    $root = Join-Path $env:TEMP ('wv2prune-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    try {
        foreach ($v in '1.0.0.1', '1.0.0.2', '1.0.0.3') {
            $d = Join-Path $root $v
            New-Item -ItemType Directory -Force -Path $d | Out-Null
            [IO.File]::WriteAllBytes((Join-Path $d 'x.dll'), [byte[]](1..4))
        }
        $removed = @(Remove-Wv2OldVersions -InstallRoot $root -KeepOld 1)
        Assert-Equal 2 $removed.Count '应删掉两个旧版本'
        Assert-True (Test-Path -LiteralPath (Join-Path $root '1.0.0.3')) '最新版本应保留'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root '1.0.0.1'))) '最旧版本应删除'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root '1.0.0.2'))) '中间版本应删除'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B6 没有 WebView2 进程时，运行汇总不能因 $null.Count 抛异常' {
    $emptyRoot = Join-Path $env:TEMP ('wv2-empty-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $emptyRoot | Out-Null
    try {
        $sum = Get-Wv2RunningSummary -InstallRoot $emptyRoot
        Assert-Equal 0 $sum.total '空目录应报告 0 个进程'
        Assert-Equal 0 @($sum.items).Count '空目录不应有宿主分组'
    } finally {
        Remove-Item -LiteralPath $emptyRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B5 联动模式：26 个硬链接 + 2 个实拷，Edge 目录被移走仍可用' {
    $linkRoot = Join-Path $env:TEMP ('wv2link-test-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $out = & (Join-Path $repoRoot 'tests\make-fixture.ps1') -Version $fixtureVer -OutDir (Join-Path $linkRoot 'fx')
        $payload = @($out | Where-Object { Test-Path -LiteralPath $_ })[-1]
        Assert-True ($payload -and (Test-Path -LiteralPath $payload)) '应生成假 payload'

        $profile = Get-Wv2Profile -Version $fixtureVer
        $edgeVer = Join-Path $linkRoot ('Edge\' + $fixtureVer)
        New-Item -ItemType Directory -Force -Path $edgeVer | Out-Null
        foreach ($f in ($profile.files | Where-Object { $_.linkMode -eq 'link' })) {
            $dst = Join-Path $edgeVer $f.target
            $d = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $dst -Force
        }
        Assert-Equal 26 @(Get-ChildItem $edgeVer -Recurse -File).Count 'Edge 树只放 26 个可链接文件'

        $instRoot = Join-Path $linkRoot 'WebView\Application'
        New-Item -ItemType Directory -Force -Path $instRoot | Out-Null
        $resJson = Join-Path $linkRoot 'link.json'
        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Link -Version $fixtureVer -EdgeRoot $linkRoot `
            -FallbackDir $payload -InstallRoot $instRoot -SkipRegistry -AllowRunning -Result $resJson -Quiet *> $null
        Assert-Equal 0 $LASTEXITCODE 'Link 退出码'

        $res = Read-Wv2Json -Path $resJson
        Assert-Equal 'ok' $res.status '联动状态'
        Assert-Equal 26 @($res.linked).Count '硬链接数'
        Assert-Equal 2 @($res.copied).Count '实拷数'
        Assert-True $res.sameVolume '应判定同卷'

        $target = Join-Path $instRoot $fixtureVer
        Assert-Equal 28 @(Get-ChildItem $target -Recurse -File).Count '联动目录文件数'
        $links = @(& fsutil.exe hardlink list (Join-Path $target 'msedge.dll') 2>&1 | Where-Object { $_ })
        Assert-Equal 2 $links.Count 'msedge.dll 应有两条路径'
        $copyLinks = @(& fsutil.exe hardlink list (Join-Path $target 'msedgewebview2.exe') 2>&1 | Where-Object { $_ })
        Assert-Equal 1 $copyLinks.Count 'msedgewebview2.exe 应是实拷（单路径）'

        # 断链演练：把 Edge 树移走，WebView2 目录应保持完整（硬链接持有数据）
        Rename-Item -LiteralPath (Join-Path $linkRoot 'Edge') -NewName 'Edge_moved'
        Assert-Equal 28 @(Get-ChildItem $target -Recurse -File).Count '移走 Edge 后文件仍在'
        Assert-Equal 2 @(& fsutil.exe hardlink list (Join-Path $target 'msedge.dll') 2>&1 | Where-Object { $_ }).Count '移走 Edge 后硬链接仍有效'
        Rename-Item -LiteralPath (Join-Path $linkRoot 'Edge_moved') -NewName 'Edge'
    } finally {
        if (Test-Path -LiteralPath $linkRoot) { Remove-Item -LiteralPath $linkRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Test-Case 'B11 安装器路径：fallback 就是已装目录时，也能改成硬链接' {
    # 对应安装器行为：文件先由 Inno 铺好，然后 Link -FallbackDir <已装目录>
    $root = Join-Path $env:TEMP ('wv2selfb-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $out = & (Join-Path $repoRoot 'tests\make-fixture.ps1') -Version $fixtureVer -OutDir (Join-Path $root 'fx')
        $payload = @($out | Where-Object { Test-Path -LiteralPath $_ })[-1]
        $profile = Get-Wv2Profile -Version $fixtureVer

        $edgeVer = Join-Path $root ('Edge\' + $fixtureVer)
        foreach ($f in ($profile.files | Where-Object { $_.linkMode -eq 'link' })) {
            $ed = Join-Path $edgeVer $f.target
            $edd = Split-Path -Parent $ed
            if (-not (Test-Path -LiteralPath $edd)) { New-Item -ItemType Directory -Force -Path $edd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $ed -Force
        }

        # 已装目录 = 完整 28 个文件（模拟安装器刚铺完）
        $instRoot = Join-Path $root 'WebView\Application'
        $target = Join-Path $instRoot $fixtureVer
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        foreach ($f in $profile.files) {
            $d = Join-Path $target $f.target
            $dd = Split-Path -Parent $d
            if (-not (Test-Path -LiteralPath $dd)) { New-Item -ItemType Directory -Force -Path $dd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $d -Force
        }

        $resJson = Join-Path $root 'link.json'
        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Link -Version $fixtureVer -EdgeRoot $root `
            -FallbackDir $target -InstallRoot $instRoot -SkipRegistry -AllowRunning -Result $resJson -Quiet *> $null
        Assert-Equal 0 $LASTEXITCODE 'fallback=已装目录时联动应成功'

        $res = Read-Wv2Json -Path $resJson
        Assert-Equal 'ok' $res.status 'status'
        Assert-Equal 26 @($res.linked).Count '链接数'
        Assert-Equal 2 @($res.copied).Count '实拷数（从原目录暂存后拷回）'
        Assert-Equal 28 @(Get-ChildItem $target -Recurse -File).Count '文件数'
        Assert-Equal 2 @(& fsutil.exe hardlink list (Join-Path $target 'msedge.dll') 2>&1 | Where-Object { $_ }).Count 'msedge.dll 应双路径'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B10 只给 -PayloadZip 也能联动（无需先下 187 MB 安装包）' {
    $root = Join-Path $env:TEMP ('wv2zipfb-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $out = & (Join-Path $repoRoot 'tests\make-fixture.ps1') -Version $fixtureVer -OutDir $root -AsZip
        $payload = @($out | Where-Object { Test-Path -LiteralPath $_ })[-1]
        $zip = Join-Path $root 'fixture.zip'
        Assert-True (Test-Path -LiteralPath $zip) '应生成 fixture.zip'

        $profile = Get-Wv2Profile -Version $fixtureVer
        $edgeVer = Join-Path $root ('Edge\' + $fixtureVer)
        foreach ($f in ($profile.files | Where-Object { $_.linkMode -eq 'link' })) {
            $ed = Join-Path $edgeVer $f.target
            $edd = Split-Path -Parent $ed
            if (-not (Test-Path -LiteralPath $edd)) { New-Item -ItemType Directory -Force -Path $edd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $ed -Force
        }
        $instRoot = Join-Path $root 'WebView\Application'
        New-Item -ItemType Directory -Force -Path $instRoot | Out-Null
        $resJson = Join-Path $root 'link.json'

        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Link -Version $fixtureVer -EdgeRoot $root `
            -PayloadZip $zip -InstallRoot $instRoot -SkipRegistry -AllowRunning -Result $resJson -Quiet *> $null
        Assert-Equal 0 $LASTEXITCODE '带 -PayloadZip 的联动应成功'

        $res = Read-Wv2Json -Path $resJson
        Assert-Equal 'ok' $res.status 'status'
        Assert-Equal 26 @($res.linked).Count '链接数'
        Assert-Equal 2 @($res.copied).Count '实拷数（来自 zip）'
        $target = Join-Path $instRoot $fixtureVer
        Assert-Equal 28 @(Get-ChildItem $target -Recurse -File).Count '文件数'
        Assert-True (Test-Path -LiteralPath (Join-Path $target 'msedgewebview2.exe')) '实拷文件应就位'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B12 重建联动不再"先删目录"：打开着的文件不被打断' {
    # 真机事故：重装时旧版本目录被整个删掉再重建，那几秒内启动的 Clash 报"找不到 WebView2 运行时"
    $root = Join-Path $env:TEMP ('wv2atomic-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    $fs = $null
    try {
        $out = & (Join-Path $repoRoot 'tests\make-fixture.ps1') -Version $fixtureVer -OutDir (Join-Path $root 'fx')
        $payload = @($out | Where-Object { Test-Path -LiteralPath $_ })[-1]
        $profile = Get-Wv2Profile -Version $fixtureVer
        $edgeVer = Join-Path $root ('Edge\' + $fixtureVer)
        foreach ($f in ($profile.files | Where-Object { $_.linkMode -eq 'link' })) {
            $ed = Join-Path $edgeVer $f.target
            $edd = Split-Path -Parent $ed
            if (-not (Test-Path -LiteralPath $edd)) { New-Item -ItemType Directory -Force -Path $edd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $ed -Force
        }
        $instRoot = Join-Path $root 'WebView\Application'
        $target = Join-Path $instRoot $fixtureVer
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        foreach ($f in $profile.files) {
            $d = Join-Path $target $f.target
            $dd = Split-Path -Parent $d
            if (-not (Test-Path -LiteralPath $dd)) { New-Item -ItemType Directory -Force -Path $dd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $d -Force
        }

        # 模拟"有程序正开着运行时里的文件"：不给 Delete 共享
        $held = Join-Path $target 'msedge.dll'
        $fs = [IO.File]::Open($held, 'Open', 'Read', 'ReadWrite')

        $resJson = Join-Path $root 'link.json'
        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Link -Version $fixtureVer -EdgeRoot $root `
            -FallbackDir $target -InstallRoot $instRoot -SkipRegistry -AllowRunning -Force -Result $resJson -Quiet *> $null
        Assert-Equal 0 $LASTEXITCODE '有文件被占用时也应正常返回（不报错、不删目录）'

        $res = Read-Wv2Json -Path $resJson
        Assert-Equal 'ok' $res.status '对外 status 应为 ok'
        Assert-Equal 'link-skipped-inuse' $res.mode '内部应标记为"占用跳过"'
        Assert-Equal 28 @(Get-ChildItem $target -Recurse -File).Count '文件数应保持 28'
        Assert-Equal 0 @($res.linked).Count '占用跳过时不应声称"链接了 N 个"'

        [void]$fs.Seek(0, 'Begin')
        $buf = New-Object byte[] 4
        $n = $fs.Read($buf, 0, 4)
        Assert-True ($n -eq 4) '打开着的句柄应仍能读（说明目录没被删掉）'

        $junk = @(Get-ChildItem $instRoot -Directory | Where-Object { $_.Name -like '.staging-*' -or $_.Name -like '.old-*' })
        Assert-Equal 0 $junk.Count '不应留下 staging/.old 目录'
    } finally {
        if ($fs) { $fs.Dispose() }
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B9 联动幂等：第二次跑应报 up-to-date 且不破坏链接' {
    $root = Join-Path $env:TEMP ('wv2idem-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $out = & (Join-Path $repoRoot 'tests\make-fixture.ps1') -Version $fixtureVer -OutDir (Join-Path $root 'fx')
        $payload = @($out | Where-Object { Test-Path -LiteralPath $_ })[-1]
        $profile = Get-Wv2Profile -Version $fixtureVer
        $edgeVer = Join-Path $root ('Edge\' + $fixtureVer)
        foreach ($f in ($profile.files | Where-Object { $_.linkMode -eq 'link' })) {
            $ed = Join-Path $edgeVer $f.target
            $edd = Split-Path -Parent $ed
            if (-not (Test-Path -LiteralPath $edd)) { New-Item -ItemType Directory -Force -Path $edd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $ed -Force
        }
        $instRoot = Join-Path $root 'WebView\Application'
        New-Item -ItemType Directory -Force -Path $instRoot | Out-Null
        $resJson = Join-Path $root 'link.json'

        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Link -Version $fixtureVer -EdgeRoot $root `
            -FallbackDir $payload -InstallRoot $instRoot -SkipRegistry -AllowRunning -Result $resJson -Quiet *> $null
        Assert-Equal 0 $LASTEXITCODE '第一次 Link 应成功'
        $first = Read-Wv2Json -Path $resJson
        Assert-Equal 'ok' $first.status '第一次应为 ok'

        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Link -Version $fixtureVer -EdgeRoot $root `
            -FallbackDir $payload -InstallRoot $instRoot -SkipRegistry -AllowRunning -Result $resJson -Quiet *> $null
        Assert-Equal 10 $LASTEXITCODE '第二次应返回 10（已是最新）'
        $second = Read-Wv2Json -Path $resJson
        Assert-Equal 'up-to-date' $second.status '第二次 status 应为 up-to-date'

        $target = Join-Path $instRoot $fixtureVer
        Assert-Equal 28 @(Get-ChildItem $target -Recurse -File).Count '文件数不应变化'
        Assert-Equal 2 @(& fsutil.exe hardlink list (Join-Path $target 'msedge.dll') 2>&1 | Where-Object { $_ }).Count '链接仍应在'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Test-Case 'B8 目标目录已是完整副本时，Link 必须识别成"非联动"并重建' {
    $root = Join-Path $env:TEMP ('wv2relink-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    try {
        $out = & (Join-Path $repoRoot 'tests\make-fixture.ps1') -Version $fixtureVer -OutDir (Join-Path $root 'fx')
        $payload = @($out | Where-Object { Test-Path -LiteralPath $_ })[-1]
        $profile = Get-Wv2Profile -Version $fixtureVer

    # 先造 Edge 树（链接源：26 个可链接文件）
        $edgeVer = Join-Path $root ('Edge\' + $fixtureVer)
        foreach ($f in ($profile.files | Where-Object { $_.linkMode -eq 'link' })) {
            $ed = Join-Path $edgeVer $f.target
            $edd = Split-Path -Parent $ed
            if (-not (Test-Path -LiteralPath $edd)) { New-Item -ItemType Directory -Force -Path $edd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $ed -Force
        }

        # 目标目录再铺成"完整副本"（模拟安装器铺的文件）
        $instRoot = Join-Path $root 'WebView\Application'
        $target = Join-Path $instRoot $fixtureVer
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        foreach ($f in $profile.files) {
            $d = Join-Path $target $f.target
            $dd = Split-Path -Parent $d
            if (-not (Test-Path -LiteralPath $dd)) { New-Item -ItemType Directory -Force -Path $dd | Out-Null }
            Copy-Item -LiteralPath (Join-Path $payload $f.target) -Destination $d -Force
        }
        $before = @(& fsutil.exe hardlink list (Join-Path $target 'msedge.dll') 2>&1 | Where-Object { $_ })
        Assert-Equal 1 $before.Count '前置条件：应该是单路径（完整副本）'

        $resJson = Join-Path $root 'link.json'
        & (Join-Path $repoRoot 'tools\wv2lite.ps1') -Action Link -Version $fixtureVer -EdgeRoot $root `
            -FallbackDir $payload -InstallRoot $instRoot -SkipRegistry -AllowRunning -Result $resJson -Quiet *> $null
        Assert-Equal 0 $LASTEXITCODE 'Link 退出码'

        $res = Read-Wv2Json -Path $resJson
        Assert-Equal 'ok' $res.status '不应判为 up-to-date'
        Assert-Equal 26 @($res.linked).Count '应重建出 26 个硬链接'
        $after = @(& fsutil.exe hardlink list (Join-Path $target 'msedge.dll') 2>&1 | Where-Object { $_ })
        Assert-Equal 2 $after.Count '重建后 msedge.dll 应有两条路径'
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "`n=== C 真实比对（需要 artifacts 与已安装目录） ===" -ForegroundColor Cyan
$installedRoot = Get-Wv2ApplicationRoot
$installedDirs = @()
if (Test-Path -LiteralPath $installedRoot) {
    $installedDirs = @(Get-ChildItem -LiteralPath $installedRoot -Directory | Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' })
}
$artifactsRoot = Join-Path $repoRoot 'artifacts'

if ($installedDirs.Count -eq 0) {
    Skip-Case 'C1 与已安装版本逐字节比对' '本机没有已安装的 WebView2 版本目录'
} else {
    $ver = $installedDirs[0].Name
    $stage = Join-Path $artifactsRoot ($ver + '\WebView2Lite-' + $ver + '-x64')
    if (-not (Test-Path -LiteralPath $stage)) {
        Skip-Case 'C1 与已安装版本逐字节比对' "缺产物 $stage（先跑 build.ps1 -Action BuildOnly）"
    } else {
Test-Case ('C1 与已安装版本 {0} 逐字节比对（28/28）' -f $ver) {
            $profile = Get-Wv2Profile -Version $ver
            $check = Test-Wv2Payload -Dir $stage -Profile $profile -WithHash
            Assert-True $check.Ok ('载荷自检：' + ($check.Problems -join ';'))
            $cmp = Compare-Wv2PayloadWithInstall -Dir $stage -CompareDir $installedDirs[0].FullName
            # 只要求"清单内文件逐字节一致"：安装目录里可能残留旧清单时代的文件
            # （2026-12-04 起清单删掉了 onnxruntime.dll，旧安装仍留着它），那不算差异
            Assert-True (@($cmp.Differing).Count -eq 0) ('内容不同的文件：' + (@($cmp.Differing) -join ';'))
            Assert-True (@($cmp.OnlyInSource).Count -eq 0) ('载荷有而安装目录没有：' + (@($cmp.OnlyInSource) -join ';'))
            if (@($cmp.OnlyInTarget).Count -gt 0) {
                Write-Host ('    [信息] 安装目录里清单之外的文件（旧版本残留，正常）：' + (@($cmp.OnlyInTarget) -join ', ')) -ForegroundColor DarkGray
            }
        Assert-Equal 28 $cmp.Same '一致文件数'
        }
    }
}

# 清理构造级临时目录
if (Test-Path -LiteralPath $fixtureRoot) { Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue }

# 收尾：清掉测试状态目录（必须放在 exit 之前，否则永远执行不到）
if ($script:testStateDir) { Remove-Item -LiteralPath $script:testStateDir -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host ("`n=== 结果：通过 {0} / 失败 {1} / 跳过 {2} ===" -f $script:Pass, $script:Fail, $script:Skipped) `
    $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }