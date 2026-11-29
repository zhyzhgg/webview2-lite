#Requires -Version 5.1
<#
.SYNOPSIS
    生成"假 Edge 载荷"目录，用于在没有 520 MB 真载荷时验证打包链路（CI 里编译安装包用）。
.DESCRIPTION
    只按 profiles/lite.json 的文件名造 29 个极小文件，内容随机、大小 1~2 KB。
    产物：<OutDir>\payload\WebView2Lite-<Version>-x64\...
    用 -AsZip 时额外产出 <OutDir>\fixture.zip（结构同上游：Edge\<Version>\...）。
#>
[CmdletBinding()]
param(
    [string]$Version = '0.0.0.1',
    [string]$OutDir,
    [switch]$AsZip
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'build\lib\Common.ps1')

if (-not $OutDir) { $OutDir = Join-Path $env:TEMP ('wv2-fixture-' + $Version) }
$payloadDir = Join-Path (Join-Path $OutDir 'payload') ('WebView2Lite-{0}-x64' -f $Version)
if (Test-Path -LiteralPath $payloadDir) { Remove-Item -LiteralPath $payloadDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $payloadDir | Out-Null

$profile = Get-Wv2Profile -Version $Version
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
foreach ($f in $profile.files) {
    $dst = Join-Path $payloadDir $f.target
    $d = Split-Path -Parent $dst
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    $len = 1024 + ($rng.GetHashCode() % 1024)
    if ($f.target -eq ($Version + '.manifest')) {
        # manifest 给合法内容，SxS 结构一致
        $text = "<assembly`r`n  xmlns='urn:schemas-microsoft-com:asm.v1' manifestVersion='1.0'>`r`n  <assemblyIdentity`r`n      name='$Version'`r`n      version='$Version'`r`n      type='win32'/>`r`n  <file name='msedge_elf.dll'/>`r`n</assembly>`r`n"
        [IO.File]::WriteAllText($dst, $text, (New-Object System.Text.ASCIIEncoding))
    } else {
        $bytes = New-Object byte[] $len
        $rng.GetBytes($bytes)
        [IO.File]::WriteAllBytes($dst, $bytes)
    }
}
Write-Host ("假载荷目录：{0}（{1} 个文件）" -f $payloadDir, $profile.fileCount)

if ($AsZip) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stage = Join-Path $OutDir 'zipstage'
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    $verDir = Join-Path (Join-Path $stage 'Edge') $Version
    New-Item -ItemType Directory -Force -Path $verDir | Out-Null
    Copy-Item -Path (Join-Path $payloadDir '*') -Destination $verDir -Recurse -Force
    $zip = Join-Path $OutDir 'fixture.zip'
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    [IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip)
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host ("假载荷 zip：{0}" -f $zip)
}

Write-Output $payloadDir

