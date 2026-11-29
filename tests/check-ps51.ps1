param([string]$Root = '')
# 用 Windows PowerShell 5.1 解析所有"要装到用户机器上"的脚本：5.1 对 UTF-8 无 BOM 的中文会解析失败，
# 这个检查就是防止那种情况再漏出去（CI 与本地都跑）。
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$files = @(
    (Join-Path $Root 'build\build.ps1')
    (Join-Path $Root 'tools\wv2lite.ps1')
    (Join-Path $Root 'tools\wv2probe.ps1')
) + @(Get-ChildItem (Join-Path $Root 'build\lib') -Filter '*.ps1' | ForEach-Object { $_.FullName })

$bad = 0
foreach ($p in $files) {
    if (-not (Test-Path -LiteralPath $p)) { "{0}`tMISSING" -f $p; $bad++; continue }
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) {
        $bad++
        "{0}`tERR`t{1}" -f (Split-Path $p -Leaf), $errs[0].Message
    } else {
        "{0}`tOK" -f (Split-Path $p -Leaf)
    }
}
exit $bad
