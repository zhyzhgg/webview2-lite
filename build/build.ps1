#Requires -Version 5.1
<#
.SYNOPSIS
    webview2-lite 构建入口：从 Edge 官方载荷出 WebView2 精简运行时，并（可选）编译安装包。

.DESCRIPTION
    运行时操作（安装/卸载/状态/优化/还原）在 tools\wv2lite.ps1，本脚本只管"造东西"。

    .\build.ps1 -Action BuildOnly -SourcePath E:\IDM\edge-stable-portable-x64_158.0.4370.33_v1.0.8.zip
    .\build.ps1 -Action Build     -SourcePath <zip>          # 顺带编译安装包（需要 ISCC）
    .\build.ps1 -Action Verify    -Version 158.0.4370.33 -CompareWith "<已安装目录>"
    .\build.ps1 -Action Clean

.PARAMETER IsccPath
    ISCC.exe 路径；缺省依次找 $env:WV2_ISCC、D:\DevTools\innosetup6\extracted\app\ISCC.exe、PATH。
#>
[CmdletBinding()]
param(
    [ValidateSet('BuildOnly', 'Build', 'Verify', 'Clean')]
    [string]$Action = 'BuildOnly',

    [string]$SourcePath,
    [string]$Version,
    [string]$OutDir,
    [string]$ProfilePath,
    [string]$CompareWith,
    [string]$IsccPath,
    [string]$RepoSlug = $env:GITHUB_REPOSITORY,
    [switch]$WithHash
)

$libDir = Join-Path $PSScriptRoot 'lib'
. (Join-Path $libDir 'Common.ps1')
. (Join-Path $libDir 'Payload.ps1')

$repoRoot = Get-Wv2RepoRoot
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'artifacts' }

function Resolve-TargetVersion {
    param([string]$Source, [string]$Explicit)
    if ($Explicit) { return $Explicit }
    if (-not $Source) { throw '需要 -Version 或 -SourcePath 才能确定版本' }
    $leaf = Split-Path -Leaf $Source
    if ($leaf -match '(\d+\.\d+\.\d+\.\d+)') { return $matches[1] }
    if (Test-Path -LiteralPath $Source -PathType Leaf) {
        # zip：从条目名里找版本目录
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
            $z = [IO.Compression.ZipFile]::OpenRead($Source)
            try {
                foreach ($e in $z.Entries) {
                    if ($e.FullName -match '(?<!\d)(\d+\.\d+\.\d+\.\d+)(?!\d)') { return $matches[1] }
                }
            } finally { $z.Dispose() }
        } catch { }
    }
    $child = Get-ChildItem -LiteralPath $Source -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
    if ($child) { return $child.Name }
    throw '无法从载荷源推断版本，请显式给 -Version'
}

function Invoke-BuildOnly {
    param([string]$Source, [string]$Ver)
    $profile = Get-Wv2Profile -ProfilePath $ProfilePath -Version $Ver
    # 清单自洽性：fileCount 必须等于实际条目数（不硬编码条数，改清单时只需改 lite.json）
    $profCount = @($profile.files).Count
    if ($profile.fileCount -ne $profCount) { Write-Wv2Log ("警告：清单 fileCount=$($profile.fileCount) 与实际条目 $profCount 不一致") 'warn' }

    $stageRoot = Join-Path $OutDir $Ver
    $stageDir  = Join-Path $stageRoot ('WebView2Lite-{0}-x64' -f $Ver)
    Write-Wv2Log "载荷源：$Source" 'step'
    $src = Get-Wv2PayloadSourceInfo -SourcePath $Source -Version $Ver
    Write-Wv2Log ("源类型 {0}，条目 {1} 个，版本目录前缀 '{2}'" -f $src.Kind, $src.Count, $src.Prefix)

    try {
        $res = Expand-Wv2Payload -Source $src -Profile $profile -OutDir $stageDir -SkipHash:(-not $WithHash)
    } finally {
        # 源 zip 是 OpenRead 打开的：不释放会一直锁着源文件（同一会话里再次构建会失败）
        # 目录模式的源对象没有 Archive 属性，StrictMode 2.0 下直接点取会抛
        if (Get-Wv2Prop $src 'Archive') { try { $src.Archive.Dispose() } catch { } }
    }
    Write-Wv2Log ("已取 {0} 个文件 / {1}" -f $res.FileCount, (Format-Wv2Size $res.TotalBytes)) 'ok'

    $check = Test-Wv2Payload -Dir $stageDir -Profile $profile -WithHash:$WithHash
    if (-not $check.Ok) {
        $check.Problems | Select-Object -First 20 | ForEach-Object { Write-Wv2Log "校验失败：$_" 'err' }
        # 诊断：把实际落盘的相对路径前 12 项打出来（CI 上出过"多余文件带 x64\ 前缀"的怪事）
        $actual = @(Get-ChildItem -LiteralPath $stageDir -Recurse -File -Name |
                    Sort-Object | Select-Object -First 12)
        Write-Wv2Log ('实际前 12 项：' + ($actual -join ' | ')) 'err'
        Write-Wv2Log ('源 zip 目录前缀：' + $src.Prefix + '；条目数 ' + $src.Count) 'err'
        Write-Wv2Log ('stageDir=[' + $stageDir + '] len=' + $stageDir.Length + ' outDir=[' + $OutDir + ']') 'err'
        Write-Wv2Log ('前 3 个 target：' + (($profile.files | Select-Object -First 3 | ForEach-Object { $_.target }) -join ' | ')) 'err'
        throw '载荷校验未通过'
    }
    Write-Wv2Log '载荷校验通过（数量/路径/大小一致）' 'ok'

    $report = [pscustomobject]@{
        schemaVersion = 1
        tool          = 'webview2-lite'
        version       = $Ver
        arch          = 'x64'
        profile       = $profile.profile
        fileCount     = $res.FileCount
        totalBytes    = [long]$res.TotalBytes
        source        = [pscustomobject]@{
            kind       = $src.Kind
            path       = $src.Path
            sha256     = $src.Sha256
            entryCount = $src.Count
        }
        files         = @($res.Files | ForEach-Object { [pscustomobject]@{ rel = $_.rel; size = $_.size; sha256 = $_.sha256 } })
        builtAt       = (Get-Date).ToString('o')
    }
    Write-Wv2Json -Path (Join-Path $stageRoot 'build-report.json') -Object $report

    $lines = foreach ($f in ($res.Files | Sort-Object rel)) {
        if ($f.sha256) { '{0}  {1}' -f $f.sha256, $f.rel }
    }
    if ($lines) {
        [IO.File]::WriteAllText((Join-Path $stageRoot 'SHA256SUMS.txt'), (($lines -join "`n") + "`n"),
            (New-Object System.Text.UTF8Encoding($false)))
    }

    Write-Wv2Log ("载荷目录：{0}" -f $stageDir) 'ok'
    return [pscustomobject]@{ StageDir = $stageDir; StageRoot = $stageRoot; Profile = $profile; Report = $report }
}

function Resolve-Iscc {
    param([string]$Explicit)
    $cands = @()
    if ($Explicit) { $cands += $Explicit }
    if ($env:WV2_ISCC) { $cands += $env:WV2_ISCC }
    $cands += @(
        'D:\DevTools\innosetup6\extracted\app\ISCC.exe'
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe')
    )
    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    $cmd = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Invoke-Build {
    param([string]$Ver, [string]$StageDir, [string]$StageRoot)
    $iscc = Resolve-Iscc -Explicit $IsccPath
    if (-not $iscc) { throw '找不到 ISCC.exe：用 -IsccPath 指定，或设 WV2_ISCC 环境变量' }
    $iss = Join-Path $repoRoot 'build\installer\webview2-lite.iss'
    $outInstaller = Join-Path $OutDir 'installer'
    New-Item -ItemType Directory -Force -Path $outInstaller | Out-Null

    Write-Wv2Log ("编译安装包（ISCC：{0}）" -f $iscc) 'step'
    # 安装包向导里显示的载荷体积，从构建报告取（避免写死 520.6）
    $payloadMB = '509.8'
    $payloadCount = '28'
    $repPath = Join-Path $StageRoot 'build-report.json'
    if (Test-Path -LiteralPath $repPath) {
        $rep = Read-Wv2Json -Path $repPath
        $payloadMB = ([double]$rep.totalBytes / 1MB).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
        $payloadCount = [string]$rep.fileCount
    }
    $isccArgs = @(
        "/DMyVersion=$Ver"
        "/DPayloadDir=$StageDir"
        "/DRepoRoot=$repoRoot"
        "/DOutDir=$outInstaller"
        "/DPayloadMB=$payloadMB"
        "/DPayloadCount=$payloadCount"
        $iss
    )
    $log = Join-Path $outInstaller 'iscc.log'
    & $iscc @isccArgs *> $log
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        Get-Content -LiteralPath $log -Tail 30 | ForEach-Object { Write-Wv2Log ('  ' + $_) 'err' }
        throw "ISCC 编译失败（$code），日志：$log"
    }
    $setup = Get-ChildItem -LiteralPath $outInstaller -Filter ("WebView2Lite-Setup-{0}-x64.exe" -f $Ver) | Select-Object -First 1
    if (-not $setup) { throw '编译成功但找不到输出安装包' }
    Write-Wv2Log ("安装包：{0}（{1}）" -f $setup.FullName, (Format-Wv2Size $setup.Length)) 'ok'

    # latest.json（给面板/自动更新读）
    $sha = (Get-FileHash -LiteralPath $setup.FullName -Algorithm SHA256).Hash.ToLower()
    $url = ''
    if ($RepoSlug) {
        $url = ('https://github.com/{0}/releases/download/v{1}/{2}' -f $RepoSlug, $Ver, $setup.Name)
    }
    # 从构建报告取实际值（别写死条数 / 固定字节数：换版本后大小会变）
    $repPath = Join-Path $StageRoot 'build-report.json'
    $fileCount = 0
    $installedBytes = [long]0
    if (Test-Path -LiteralPath $repPath) {
        $rep = Read-Wv2Json -Path $repPath
        $fileCount = [int]$rep.fileCount
        $installedBytes = [long]$rep.totalBytes
    }
    $latest = [pscustomobject]@{
        schemaVersion  = 1
        version        = $Ver
        arch           = 'x64'
        url            = $url
        size           = [long]$setup.Length
        sha256         = $sha
        fileCount      = $fileCount
        installedBytes = $installedBytes
        publishedAt    = (Get-Date).ToString('o')
    }
    Write-Wv2Json -Path (Join-Path $OutDir 'latest.json') -Object $latest
    [IO.File]::WriteAllText((Join-Path $OutDir 'SHA256SUMS.txt'), ("{0}  {1}`n" -f $sha, $setup.Name),
        (New-Object System.Text.UTF8Encoding($false)))
    return $setup.FullName
}

function Invoke-Verify {
    param([string]$Ver, [string]$Compare)
    $profile = Get-Wv2Profile -ProfilePath $ProfilePath -Version $Ver
    $stageDir = Join-Path (Join-Path $OutDir $Ver) ('WebView2Lite-{0}-x64' -f $Ver)
    if (-not (Test-Path -LiteralPath $stageDir)) { throw "载荷目录不存在，先跑 -Action BuildOnly：$stageDir" }
    $check = Test-Wv2Payload -Dir $stageDir -Profile $profile -WithHash
    if ($check.Ok) { Write-Wv2Log '载荷自检通过（含哈希）' 'ok' }
    else { $check.Problems | ForEach-Object { Write-Wv2Log "自检问题：$_" 'err' } }

    if ($Compare) {
        $cmp = Compare-Wv2PayloadWithInstall -Dir $stageDir -CompareDir $Compare
        $msg = '与安装目录比对：{0}/{1} 字节一致，差异 {2}，仅源 {3}，仅目标 {4}' -f `
            $cmp.Same, $cmp.Compared, $cmp.Differing.Count, $cmp.OnlyInSource.Count, $cmp.OnlyInTarget.Count
        if ($cmp.Identical) { Write-Wv2Log $msg 'ok' }
    else { Write-Wv2Log $msg 'warn'; $check.Ok = $false }   # 有差异就是校验失败，退出码要反映出来
        $cmp.Differing | ForEach-Object { Write-Wv2Log "  差异：$_" 'warn' }
        $cmp.OnlyInSource | ForEach-Object { Write-Wv2Log "  仅源有：$_" 'warn' }
        $cmp.OnlyInTarget | ForEach-Object { Write-Wv2Log "  仅目标有：$_" 'warn' }
    }
    return $check
}

Initialize-Wv2Log -Path (Join-Path $env:TEMP ('wv2lite-build-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log'))

try {
    switch ($Action) {
        'BuildOnly' {
            if (-not $SourcePath) { throw '-Action BuildOnly 需要 -SourcePath' }
            $ver = Resolve-TargetVersion -Source $SourcePath -Explicit $Version
            [void](Invoke-BuildOnly -Source $SourcePath -Ver $ver)
            exit 0
        }
        'Build' {
            if (-not $SourcePath) { throw '-Action Build 需要 -SourcePath' }
            $ver = Resolve-TargetVersion -Source $SourcePath -Explicit $Version
            $r = Invoke-BuildOnly -Source $SourcePath -Ver $ver
            [void](Invoke-Build -Ver $ver -StageDir $r.StageDir -StageRoot $r.StageRoot)
            exit 0
        }
        'Verify' {
            $ver = Resolve-TargetVersion -Source $SourcePath -Explicit $Version
            $r = Invoke-Verify -Ver $ver -Compare $CompareWith
            if ($r.Ok) { exit 0 } else { exit 20 }
        }
        'Clean' {
            if (Test-Path -LiteralPath $OutDir) {
                Write-Wv2Log ("清理产物目录：{0}" -f $OutDir) 'warn'
                Remove-Item -LiteralPath $OutDir -Recurse -Force
            }
            exit 0
        }
    }
} catch {
    Write-Wv2Log ('失败：' + $_.Exception.Message) 'err'
    if ($_.ScriptStackTrace) { Write-Wv2Log ('位置：' + $_.ScriptStackTrace) 'err' }
    exit 2
}







