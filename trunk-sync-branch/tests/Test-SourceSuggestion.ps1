$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\core\Merge.Core.ps1"
function Get-SvnInfo([string]$Target) {
    if ($Target -eq 'broken') { throw 'Unavailable source' }
    $url = $Target
    if ($Target -eq 'wc') { $url = 'https://example.test/repo/branches/release' }
    $uuid = 'repo-id'
    if ($Target -eq 'foreign') { $uuid = 'other-id' }
    [pscustomobject]@{ Url = $url; Root = 'https://example.test/repo'; Uuid = $uuid; Kind = 'dir' }
}
$project = 'https://example.test/repo/trunk/SampleGame/Client/Projects'
if ((Get-SourceSuggestion 'wc' $project).Url -cne $project) { throw 'Project path was overwritten' }
if ((Get-SourceSuggestion 'wc' '').Url -cne 'https://example.test/repo/trunk') { throw 'Empty input fallback failed' }
if ((Get-SourceSuggestion 'wc' '' 'reverse').Url -ne '') { throw 'Reverse mode must not invent a branch URL' }
foreach ($bad in @('foreign', 'broken', 'https://example.test/repo/branches/release')) {
    $failed = $false
    try { Get-SourceSuggestion 'wc' $bad } catch { $failed = $true }
    if (!$failed) { throw "Expected failure without a fallback URL: $bad" }
}
Write-Host 'PASS: preserve project source, empty fallback, reject foreign/same/unavailable source.'
