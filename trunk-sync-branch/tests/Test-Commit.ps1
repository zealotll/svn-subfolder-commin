$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\core\Merge.Core.ps1"
# Capture the launch instead of opening a real commit dialog.
function Start-Process($FilePath, $ArgumentList, $ErrorAction) {
    $script:CapturedArguments = $ArgumentList
    $script:LaunchCount++
}
$script:LaunchCount = 0
$root = Join-Path (Split-Path -Parent $PSScriptRoot) ('.test-artifacts\commit space-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory((Join-Path $root 'Module A'))
[void][IO.Directory]::CreateDirectory((Join-Path $root 'Module B'))
$paths = @(Open-ModuleCommit $root @('Module A','Module B'))
$expected = '/command:commit /path:' + (ConvertTo-NativeArgument ((Join-Path $root 'Module A'), (Join-Path $root 'Module B') -join '*'))
if ($paths.Count -ne 2 -or $script:LaunchCount -ne 1 -or $script:CapturedArguments -cne $expected) { throw 'Expected one dialog with exactly the two module directories' }
foreach ($modules in @(@('Module A','missing'), @('../outside'), @('.'))) {
    $rejected = $false
    try { Open-ModuleCommit $root $modules } catch { $rejected = $true }
    if (!$rejected -or $script:LaunchCount -ne 1) { throw 'Invalid paths must not launch the dialog' }
}
Write-Host 'PASS: single multi-directory commit launch, spaces, missing paths, traversal and root rejection.'
