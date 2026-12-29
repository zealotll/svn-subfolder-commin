$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\core\Merge.Core.ps1"
. "$PSScriptRoot\..\src\core\Workspace.Settings.ps1"
$forward = '主干 → 分支'; $reverse = '分支 → 主干'
$legacy = [pscustomobject]@{ WorkingCopy = 'branch-old'; AllowLocalChanges = $true }
$converted = Convert-WorkspaceSettings $legacy
if ($converted.BranchWorkingCopy -ne 'branch-old' -or $converted.TrunkWorkingCopy -ne '' -or !$converted.Directions[$forward].AllowLocalChanges -or $converted.Directions[$reverse].AllowLocalChanges) { throw 'Legacy migration failed' }
$oldDirections = @{}; $oldDirections[$forward] = @{ WorkingCopy = 'branch'; Revisions = '42'; MergeProperties = $false }; $oldDirections[$reverse] = @{ WorkingCopy = 'trunk'; MergeProperties = $true }
$converted = Convert-WorkspaceSettings ((@{ Directions = $oldDirections } | ConvertTo-Json -Depth 5) | ConvertFrom-Json)
if ($converted.TrunkWorkingCopy -ne 'trunk' -or $converted.BranchWorkingCopy -ne 'branch' -or $converted.Directions[$reverse].Revisions -ne '' -or
    $converted.Directions[$forward].PropertyMergeMode -ne 'MimeOnly' -or $converted.Directions[$reverse].PropertyMergeMode -ne 'All') { throw 'Direction migration failed' }
Write-Host 'PASS: legacy and per-direction migrations, missing defaults'

# Construct the production UI without starting its modal message loop.
$originalAppData = $env:LOCALAPPDATA
$testRoot = Join-Path (Split-Path -Parent $PSScriptRoot) ('.test-artifacts\workspace-' + [Guid]::NewGuid().ToString('N'))
$env:LOCALAPPDATA = $testRoot
$settingsDir = Join-Path $testRoot 'SvnModuleMerge'
[void][IO.Directory]::CreateDirectory($settingsDir)
$oldFile = Join-Path $settingsDir 'settings.json'
$legacyText = (@{ WorkingCopy = 'C:\legacy-branch'; Modules = @('A','B'); AllowLocalChanges = $true } | ConvertTo-Json)
[IO.File]::WriteAllText($oldFile, $legacyText, [Text.UTF8Encoding]::new($true))
$timer = $null; $form = $null
try {
    $script:UiRoot = (Resolve-Path -LiteralPath "$PSScriptRoot\..\src\ui").Path
    $ui = [IO.File]::ReadAllText((Join-Path $script:UiRoot 'Merge.UI.ps1'))
    $ui = $ui.Replace('$PSScriptRoot', '${script:UiRoot}')
    Invoke-Expression $ui.Substring(0, $ui.IndexOf('$timer.Start()'))
    if ($trunk.Text -ne '' -or $branch.Text -ne 'C:\legacy-branch') { throw 'Startup migration failed' }
    $backup = @(Get-ChildItem $settingsDir -Filter '*.bak')
    if ($backup.Count -ne 1 -or [IO.File]::ReadAllText($backup[0].FullName) -ne $legacyText) { throw 'Migration backup failed' }
    if ($continueOnConflict.Checked) { throw 'Legacy settings enabled continue-on-conflict' }
    if ($propertyMode.Text -ne '仅 MIME 类型' -or $propertyMode.Items.Count -ne 3) { throw 'Default property mode or choices are incorrect' }
    $trunk.Text = 'C:\trunk'; $branch.Text = 'C:\branch'; $revisions.Text = '42'; $allowLocal.Checked = $true
    $continueOnConflict.Checked = $true
    Save-Settings
    $direction.SelectedIndex = 1
    if ($trunk.Text -ne 'C:\trunk' -or $branch.Text -ne 'C:\branch' -or $revisions.Text -ne '' -or $allowLocal.Checked -or $continueOnConflict.Checked -or $null -ne $script:Analysis) { throw 'Direction switch isolation failed' }
    $revisions.Text = '99'; $propertyMode.SelectedIndex = 1
    $saved = Get-Content $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($saved.Directions.$reverse.PropertyMergeMode -ne 'None') { throw 'Changing the dropdown must save the selected direction' }
    $direction.SelectedIndex = 0
    if ($revisions.Text -ne '42' -or !$allowLocal.Checked -or $propertyMode.Text -ne '仅 MIME 类型' -or !$continueOnConflict.Checked) { throw 'Options restore failed' }
    # Capture UI dispatch, not an actual commit process.
    function Start-Operation($Kind, $Payload) {
        $script:CapturedKind = $Kind
        $script:Captured = $Payload
    }
    $form.ShowInTaskbar = $false; $form.StartPosition = 'Manual'; $form.Location = New-Object Drawing.Point(-20000,-20000); $form.Show()
    foreach ($index in @(0,1)) {
        $direction.SelectedIndex = $index
        $commitTrunk.PerformClick(); if ($script:Captured.Path -ne 'C:\trunk') { throw 'Trunk commit changed direction' }
        $commitBranch.PerformClick(); if ($script:Captured.Path -ne 'C:\branch') { throw 'Branch commit changed direction' }
        $commitAndSync.PerformClick()
        if (!$script:Captured.ContinueOnConflict -or $script:Captured.PropertyMergeMode -ne 'MimeOnly') { throw 'Sync must use the forward direction options' }
    }
    # Deliver a conflict result through the production timer callback.
    $script:CapturedKind = ''
    $script:ConflictDialog = $null
    function Show-SyncCommitReview {
        [pscustomobject]@{ Error = ''; Analysis = $null; Revision = 42; ConflictPaths = @('C:\branch\A\file.txt'); ChangedModules = @('B') }
    }
    function Show-UiMessage($Owner, $Message, $Title) {
        $script:ConflictDialog = @{ Message = $Message; Title = $Title }
    }
    $reviewJob = [PowerShell]::Create()
    try {
        [void]$reviewJob.AddScript('$null')
        $handle = $reviewJob.BeginInvoke()
        if (!$handle.AsyncWaitHandle.WaitOne(5000)) { throw 'Review job did not complete' }
        $script:Job = @{ Kind = 'sync-review'; Payload = @{}; Shell = $reviewJob; Handle = $handle; ProgressQueue = $null }
        $tick = $timer.GetType().GetMethod('OnTick', [Reflection.BindingFlags]'NonPublic, Instance')
        [void]$tick.Invoke($timer, @([EventArgs]::Empty))
        if ($script:CapturedKind -or !$script:ConflictDialog -or $script:ConflictDialog.Title -ne '分支有冲突待处理' -or
            $script:ConflictDialog.Message -notlike '*C:\branch\A\file.txt*') { throw 'Sync should show conflict paths without opening branch commit' }
        Write-Host 'PASS: sync shows remaining conflict paths without dispatching branch commit'
    } finally { $reviewJob.Dispose() }
    $layout.RowStyles[7].Height = 26
    foreach ($mergeError in @('模块 A 存在冲突，已停止后续模块。', '')) {
        $mergeJob = [PowerShell]::Create()
        try {
            $result = [pscustomobject]@{ Analysis = $null; Error = $mergeError; ConflictPaths = @('C:\branch\A\file.txt'); UpdateModule = '' }
            [void]$mergeJob.AddScript('param($Result) $Result').AddArgument($result)
            $handle = $mergeJob.BeginInvoke()
            if (!$handle.AsyncWaitHandle.WaitOne(5000)) { throw 'Merge job did not complete' }
            $mergeProgressBar.Show()
            $mergePercentLabel.Show()
            $mergeProgressLabel.Text = '合并中'
            $script:Job = @{
                Kind = 'merge'; Payload = @{ DryRun = $false }; Shell = $mergeJob; Handle = $handle
                ProgressQueue = [Collections.Concurrent.ConcurrentQueue[object]]::new(); Progress = $null
            }
            [void]$tick.Invoke($timer, @([EventArgs]::Empty))
            $expected = if ($mergeError) { '操作停止 · 合并中' } else { '合并已执行 · 1 处冲突待处理' }
            if ($mergeProgressBar.Visible -or $mergePercentLabel.Visible -or !$mergeProgressLabel.Visible -or $mergeProgressLabel.Text -ne $expected) {
                throw 'A completed merge with conflicts must hide the progress controls and keep its result text'
            }
        } finally { $mergeJob.Dispose() }
    }
    Write-Host 'PASS: stopped and continued merges with conflicts hide the progress bar and percentage'
    foreach ($size in @(@(1100,830),@(900,700))) {
        $form.Size = New-Object Drawing.Size($size[0],$size[1]); $form.PerformLayout(); $inputs.PerformLayout(); $buttons.PerformLayout()
        if ($trunk.Bottom -gt $branch.Top -or $infoBranch.Right -gt $inputs.ClientSize.Width -or $continueOnConflict.Bottom -gt $buttons.ClientSize.Height -or $continueOnConflict.Right -gt $buttons.ClientSize.Width) { throw 'Layout overlaps or clips controls' }
        if ($propertyMode.Bottom -gt $buttons.ClientSize.Height -or $propertyMode.Right -gt $buttons.ClientSize.Width -or $propertyModeLabel.Right -gt $propertyMode.Left) { throw 'Property mode controls overlap or clip' }
        $directionPanel.PerformLayout()
        foreach ($child in $directionPanel.Controls) {
            if ($child.Top -lt 0 -or $child.Bottom -gt $directionPanel.ClientSize.Height -or $child.Right -gt $directionPanel.ClientSize.Width) { throw "First row control clipped: $($child.Text) bounds=$($child.Bounds) parent=$($directionPanel.ClientSize)" }
        }
        if ($directionPanel.Bottom -gt $trunk.Top) { throw 'First row overlaps workspace input' }
    }
    Save-Settings
    $loaded = Convert-WorkspaceSettings (Get-Content $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json)
    if ($loaded.TrunkWorkingCopy -ne 'C:\trunk' -or $loaded.Directions[$reverse].Revisions -ne '99' -or !$loaded.Directions[$forward].ContinueOnConflict -or $loaded.Directions[$reverse].ContinueOnConflict -or
        $loaded.Directions[$forward].PropertyMergeMode -ne 'MimeOnly' -or $loaded.Directions[$reverse].PropertyMergeMode -ne 'None') { throw 'Persistence failed' }
    Write-Host 'PASS: production UI direction isolation, persistence, fixed commit dispatch, two layout sizes'
} finally { if ($timer) { $timer.Dispose() }; if ($form) { $form.Dispose() }; $env:LOCALAPPDATA = $originalAppData }
