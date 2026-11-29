#Requires -Version 5.1
<#
  webview2-lite · 载荷层
  从 Edge 官方载荷（zip 或已解开的版本目录）里按保留清单挑出 29 个文件，
  落到 staging 目录，并产出可核对的构建报告。
#>

function Get-Wv2PayloadSourceInfo {
    <#
      .SYNOPSIS
        打开载荷源，返回 zip 内条目表或目录模式标记。
    #>
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$Version
    )
    if (-not (Test-Path -LiteralPath $SourcePath)) { throw "载荷源不存在：$SourcePath" }

    if (Test-Path -LiteralPath $SourcePath -PathType Leaf) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        $zip = [IO.Compression.ZipFile]::OpenRead($SourcePath)
        try {
            $entries = @{}
            $prefix = $null
            # Compress-Archive 写出的条目分隔符可能是反斜杠，统一成反斜杠再判断
            $norm = foreach ($e in $zip.Entries) { [pscustomobject]@{ Entry = $e; Full = ($e.FullName -replace '/', '\') } }
            $hit = $norm | Where-Object { $_.Full -match ('(^|\\)' + [regex]::Escape($Version) + '\\') } | Sort-Object { $_.Full.Length } | Select-Object -First 1
            if (-not $hit) { throw "zip 内找不到版本目录 $Version（可能下载的是别的版本）" }
            $idx = $hit.Full.IndexOf($Version + '\', [StringComparison]::OrdinalIgnoreCase)
            $prefix = $hit.Full.Substring(0, $idx + $Version.Length + 1)
            $dup = @{}
            foreach ($e in $norm) {
                if (-not $e.Full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $rel = $e.Full.Substring($prefix.Length)
                if ([string]::IsNullOrWhiteSpace($rel) -or $rel.EndsWith('\')) { continue }
                if ($dup.ContainsKey($rel)) { continue }
                $dup[$rel] = $e.Entry
            }
            return [pscustomobject]@{
                Kind    = 'zip'
                Path    = (Resolve-Path -LiteralPath $SourcePath).Path
                Prefix  = $prefix
                Entries = $dup
                Count   = $dup.Count
                Sha256  = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256).Hash.ToLower()
                Archive = $zip
            }
        } catch {
            $zip.Dispose()
            throw
        }
    }

    # 目录模式：SourcePath 可以是 <...>\<ver>\ 本身，也可以是包含 <ver> 子目录的上一级
    $verDir = $null
    if ((Split-Path -Leaf $SourcePath) -eq $Version) { $verDir = (Resolve-Path -LiteralPath $SourcePath).Path }
    else {
        $cand = Join-Path $SourcePath $Version
        if (Test-Path -LiteralPath $cand -PathType Container) { $verDir = (Resolve-Path -LiteralPath $cand).Path }
    }
    if (-not $verDir) { throw "目录模式下找不到版本目录 $Version（给了 $SourcePath）" }

    return [pscustomobject]@{
        Kind    = 'dir'
        Path    = $verDir
        Prefix  = ''
        Entries = $null
        Count   = @(Get-ChildItem -LiteralPath $verDir -Recurse -File).Count
        Sha256  = $null
    }
}

function Expand-Wv2Payload {
    <#
      .SYNOPSIS
        按保留清单把 29 个文件写进 OutDir（不整包解压）。
      .OUTPUTS
        [pscustomobject] Files = @({ rel; size; sha256 })
    #>
    param(
        [Parameter(Mandatory)]$Source,
        [Parameter(Mandatory)]$Profile,
        [Parameter(Mandatory)][string]$OutDir,
        [switch]$SkipHash
    )
    if (Test-Path -LiteralPath $OutDir) { Remove-Item -LiteralPath $OutDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

    $written = New-Object System.Collections.ArrayList
    $missing = New-Object System.Collections.ArrayList

    if ($Source.Kind -eq 'zip') {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        $zip = $Source.Archive
        $ownArchive = $false
        try {
            if (-not $zip) {
                $zip = [IO.Compression.ZipFile]::OpenRead($Source.Path)
                $ownArchive = $true
            }
            foreach ($f in $Profile.files) {
                $key = $f.rel
                $entry = $null
                if ($Source.Entries.ContainsKey($key)) { $entry = $Source.Entries[$key] }
                elseif ($f.rel -eq '<ver>.manifest') {
                    $mk = $Profile.version + '.manifest'
                    if ($Source.Entries.ContainsKey($mk)) { $entry = $Source.Entries[$mk] }
                }
                if (-not $entry) { [void]$missing.Add($f.rel); continue }

                $dest = Join-Path $OutDir $f.target
                $destDir = Split-Path -Parent $dest
                if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
                [void][IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)

                $size = (Get-Item -LiteralPath $dest).Length
                $hash = $null
                if (-not $SkipHash) { $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLower() }
                [void]$written.Add([pscustomobject]@{ rel = $f.target; size = $size; sha256 = $hash })
                Write-Verbose ("  + {0} ({1})" -f $f.target, (Format-Wv2Size $size))
            }
        } finally { if ($ownArchive) { $zip.Dispose() } }
    }
    else {
        foreach ($f in $Profile.files) {
            $srcName = $f.rel
            if ($f.rel -eq '<ver>.manifest') { $srcName = $Profile.version + '.manifest' }
            $src = Join-Path $Source.Path $srcName
            if (-not (Test-Path -LiteralPath $src)) { [void]$missing.Add($f.rel); continue }
            $dest = Join-Path $OutDir $f.target
            $destDir = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
            Copy-Item -LiteralPath $src -Destination $dest -Force
            $size = (Get-Item -LiteralPath $dest).Length
            $hash = $null
            if (-not $SkipHash) { $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLower() }
            [void]$written.Add([pscustomobject]@{ rel = $f.target; size = $size; sha256 = $hash })
        }
    }

    if ($missing.Count -gt 0) {
        $msg = "载荷缺件 $($missing.Count) 个：" + ($missing -join ', ')
        throw $msg
    }
    return [pscustomobject]@{
        Files       = @($written)
        FileCount   = $written.Count
        TotalBytes  = ($written | Measure-Object -Property size -Sum).Sum
    }
}

function Test-Wv2Payload {
    <#
      .SYNOPSIS
        校验 staging 目录与保留清单一致（数量/相对路径/大小，可选哈希）。
    #>
    param(
        [Parameter(Mandatory)][string]$Dir,
        [Parameter(Mandatory)]$Profile,
        [switch]$WithHash
    )
    $problems = New-Object System.Collections.ArrayList
    $present = @{}
    if (-not (Test-Path -LiteralPath $Dir)) { throw "目录不存在：$Dir" }
    # 用 -Name 让 provider 直接给出相对路径：不能用字符串截取，根是 8.3 短名时长度对不上（CI 踩过）
    foreach ($rel in @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Name)) {
        $present[$rel] = (Get-Item -LiteralPath (Join-Path $Dir $rel))
    }
    $strict = ($Profile.PSObject.Properties['referenceVersion'] -and $Profile.version -eq $Profile.referenceVersion)
    foreach ($f in $Profile.files) {
        if (-not $present.ContainsKey($f.target)) { [void]$problems.Add("缺少 $($f.target)"); continue }
        $fi = $present[$f.target]
        if ($fi.Length -le 0) { [void]$problems.Add("空文件 $($f.target)") }
        if ($strict -and $fi.Length -ne $f.size -and $f.size -gt 0) {
            [void]$problems.Add("大小不符 $($f.target)：期望 $($f.size)，实际 $($fi.Length)")
        }
        if ($WithHash -and $strict -and $f.sha256) {
            $h = (Get-FileHash -LiteralPath $fi.FullName -Algorithm SHA256).Hash.ToLower()
            if ($h -ne $f.sha256) { [void]$problems.Add("哈希不符 $($f.target)") }
        }
    }
    $expected = @($Profile.files | ForEach-Object { $_.target })
    foreach ($rel in $present.Keys) {
        if ($expected -notcontains $rel) { [void]$problems.Add("多余文件 $rel") }
    }
    return [pscustomobject]@{ Ok = ($problems.Count -eq 0); Problems = @($problems) }
}

function Compare-Wv2PayloadWithInstall {
    <#
      .SYNOPSIS
        staging 目录 vs 已安装版本目录：逐文件 SHA256 比对（用于"字节级复刻"验收）。
    #>
    param(
        [Parameter(Mandatory)][string]$Dir,
        [Parameter(Mandatory)][string]$CompareDir
    )
    if (-not (Test-Path -LiteralPath $CompareDir)) { throw "对照目录不存在：$CompareDir" }
    $a = @{}; $b = @{}
    foreach ($rel in @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Name)) {
        $a[$rel] = (Join-Path $Dir $rel)
    }
    foreach ($rel in @(Get-ChildItem -LiteralPath $CompareDir -Recurse -File -Name)) {
        $b[$rel] = (Join-Path $CompareDir $rel)
    }
    $same = 0; $diff = New-Object System.Collections.ArrayList; $onlyA = New-Object System.Collections.ArrayList; $onlyB = New-Object System.Collections.ArrayList
    foreach ($k in $b.Keys) {
        if (-not $a.ContainsKey($k)) { [void]$onlyB.Add($k); continue }
        $ha = (Get-FileHash -LiteralPath $a[$k] -Algorithm SHA256).Hash
        $hb = (Get-FileHash -LiteralPath $b[$k] -Algorithm SHA256).Hash
        if ($ha -eq $hb) { $same++ } else { [void]$diff.Add($k) }
    }
    foreach ($k in $a.Keys) { if (-not $b.ContainsKey($k)) { [void]$onlyA.Add($k) } }
    return [pscustomobject]@{
        Same        = $same
        Compared    = $b.Count
        Differing   = @($diff)
        OnlyInSource = @($onlyA)
        OnlyInTarget = @($onlyB)
        Identical   = ($diff.Count -eq 0 -and $onlyA.Count -eq 0 -and $onlyB.Count -eq 0)
    }
}


