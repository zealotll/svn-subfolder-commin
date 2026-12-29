Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
. "$PSScriptRoot\Ui.Appearance.ps1"
. "$PSScriptRoot\..\core\Merge.Core.ps1"
. "$PSScriptRoot\..\core\Workspace.Settings.ps1"
. "$PSScriptRoot\ModuleLists.UI.ps1"
. "$PSScriptRoot\Commit.Sync.UI.ps1"
$script:Settings = Convert-WorkspaceSettings $null
$script:CorePath = (Resolve-Path -LiteralPath "$PSScriptRoot\..\core\Merge.Core.ps1").Path
$script:ConfigPath = Join-Path $env:LOCALAPPDATA 'SvnModuleMerge\settings.json'
$script:Modules = @('Main/Assets/Scripts', 'Main/Assets/Art/UI')
$script:Analysis = $null
$script:Job = $null
$script:Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
$script:LoadingDirection = $false
$script:CurrentDirection = '主干 → 分支'

function Show-Error([string]$Message) { [void](Show-UiMessage ([Windows.Forms.Form]::ActiveForm) $Message 'SVN 模块合并') }
function Show-UpdateChoice([string]$Module) {
    $prompt = New-Object Windows.Forms.Form
    $prompt.Font = $script:UiFont
    $prompt.Text = '是否更新模块？'; $prompt.ClientSize = New-Object Drawing.Size(550, 180)
    $prompt.StartPosition = 'CenterParent'; $prompt.FormBorderStyle = 'FixedDialog'; $prompt.MaximizeBox = $false; $prompt.MinimizeBox = $false
    $description = New-Object Windows.Forms.Label
    $description.Dock = 'Fill'; $description.Padding = New-Object Windows.Forms.Padding(15)
    $description.Text = "模块 $Module 的工作副本版本不一致。`r`n`r`n更新后合并：更新成功后重新分析并继续本次操作，跳过已完成模块。`r`n是：只更新。否：不更新。更新产生冲突时会停止。"
    $actions = New-Object Windows.Forms.FlowLayoutPanel
    $actions.Dock = 'Bottom'; $actions.Height = 42; $actions.FlowDirection = 'RightToLeft'
    foreach ($item in @(@('否', 'Cancel'), @('是', 'Yes'), @('更新后合并', 'Retry'))) {
        $button = New-Object Windows.Forms.Button; $button.Text = $item[0]; $button.Width = 120; $button.Height = 30; $button.DialogResult = $item[1]
        $actions.Controls.Add($button)
        if ($item[1] -eq 'Cancel') { $prompt.CancelButton = $button }
    }
    $prompt.Controls.Add($description); $prompt.Controls.Add($actions)
    try { return $prompt.ShowDialog($form) } finally { $prompt.Dispose() }
}
function Add-Log([string]$Message) {
    $start = $log.TextLength
    $log.Select($start, 0); $log.SelectionColor = $log.ForeColor
    $log.AppendText($Message + "`r`n")
    foreach ($match in [regex]::Matches($log.Text.Substring($start), '合并完成')) {
        $log.Select($start + $match.Index, $match.Length)
        $log.SelectionColor = [Drawing.Color]::Green
    }
    $log.Select($log.TextLength, 0); $log.SelectionColor = $log.ForeColor
    $log.ScrollToCaret()
}
function Invalidate-Analysis { $script:Analysis = $null; $grid.Rows.Clear(); $unmatched.Clear(); $exclude.Checked = $false; $preview.Enabled = $false; $merge.Enabled = $false }
function Save-Settings([string]$ForDirection = $null) {
    if ($script:LoadingDirection) { return }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($script:ConfigPath))
    $key = if ($ForDirection) { $ForDirection } else { [string]$direction.SelectedItem }
    $script:Settings.Directions[$key] = @{ Revisions = $revisions.Text; AllowLocalChanges = $allowLocal.Checked; PropertyMergeMode = $propertyModeIds[$propertyMode.SelectedIndex]; UpdateBeforeMerge = $updateBeforeMerge.Checked; ContinueOnConflict = $continueOnConflict.Checked }
    $script:Settings.TrunkWorkingCopy = $trunk.Text; $script:Settings.BranchWorkingCopy = $branch.Text
    $script:Settings.Modules = @($script:Modules)
    Write-SettingsFile $script:Settings
}
function Write-SettingsFile($data) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($script:ConfigPath))
    $temp = $script:ConfigPath + '.tmp'
    [IO.File]::WriteAllText($temp, ($data | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $true))
    Move-Item -LiteralPath $temp -Destination $script:ConfigPath -Force
}
function Refresh-ModuleSelector {
    $script:LoadingLists = $true
    try {
        $moduleSelector.Items.Clear()
        foreach ($list in $script:Settings.ModuleLists) { [void]$moduleSelector.Items.Add($list.Name) }
        for ($i=0; $i -lt $script:Settings.ModuleLists.Count; $i++) {
            if ($script:Settings.ModuleLists[$i].Id -ceq $script:Settings.ActiveModuleListId) {
                $moduleSelector.SelectedIndex = $i; $script:Modules = @($script:Settings.ModuleLists[$i].Paths)
            }
        }
    } finally { $script:LoadingLists = $false }
}
function Set-Busy([bool]$Busy) {
    $moduleSelector.Enabled = !$Busy
    $commitTrunk.Enabled = !$Busy; $commitBranch.Enabled = !$Busy; $commitAndSync.Enabled = !$Busy
    $propertyMode.Enabled = !$Busy
    $updateBeforeMerge.Enabled = !$Busy
    $continueOnConflict.Enabled = !$Busy
    foreach ($control in @($direction, $trunk, $branch, $revisions, $browseTrunk, $browseBranch, $infoTrunk, $infoBranch, $analyze, $chooseVersions, $editModules, $grid, $exclude, $allowLocal)) { $control.Enabled = !$Busy }
    $preview.Enabled = !$Busy -and $null -ne $script:Analysis
    $merge.Enabled = !$Busy -and $null -ne $script:Analysis
    $form.UseWaitCursor = $Busy
}
function Load-Direction([string]$Key) {
    $script:LoadingDirection = $true
    try {
        $entry = $script:Settings.Directions[$Key]
        $revisions.Text = [string]$entry.Revisions
        $allowLocal.Checked = [bool]$entry.AllowLocalChanges
        $propertyMode.SelectedIndex = [Array]::IndexOf($propertyModeIds, $entry.PropertyMergeMode)
        $updateBeforeMerge.Checked = [bool]$entry.UpdateBeforeMerge
        $continueOnConflict.Checked = [bool]$entry.ContinueOnConflict
        Invalidate-Analysis
    } finally { $script:LoadingDirection = $false }
}
function New-OperationJob([string]$Kind, $Payload) {
    $ps = [PowerShell]::Create()
    $progressQueue = if ($Kind -in @('preview', 'merge', 'update-merge', 'update-module', 'sync-execute')) {
        New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    }
    try {
        [void]$ps.AddScript({
            param($CorePath, $Queue, $OperationProgress, $Kind, $Payload)
            $ErrorActionPreference = 'Stop'
            . $CorePath
            $script:LogQueue = $Queue
            $script:ProgressQueue = $OperationProgress
            switch ($Kind) {
                'update-module' {
                    Write-OperationProgress '正在更新模块' 0 1 $Payload.Module
                    Update-MergeModule $Payload.Analysis $Payload.Module
                    Write-OperationProgress '更新完成' 1 1
                }
                'update-merge' { Resume-ModuleMerge $Payload $Payload.Module }
                'info' { Get-WorkspaceInfo $Payload.Path }
                'commit-workspace' { Get-WorkspaceCommitPaths $Payload.Path $Payload.Modules }
                'sync-review' { New-SyncCommitReview $Payload }
                'sync-execute' { Invoke-TrunkCommitAndSync $Payload }
                'sync-branch-dialog' { Open-ModuleCommit $Payload.Path $Payload.Modules $Payload.Message }
                'versions' {
                    $path = if ($Payload.Direction -eq '分支 → 主干') { $Payload.Branch } else { $Payload.Trunk }
                    $origin = Get-WorkspaceInfo $path
                    Get-RevisionLog $origin.Url 200
                }
                'analyze' {
                    $context = Get-WorkspaceContext $Payload.Trunk $Payload.Branch $Payload.Direction
                    New-MergeAnalysis $context.WorkingCopy $context.SourceUrl $Payload.Revisions $Payload.Modules $context.Direction
                }
                default { Invoke-ModuleMerge $Payload.Analysis $Payload.Selected ($Kind -eq 'preview') $Payload.Exclude $Payload.AllowLocalChanges $Payload.PropertyMergeMode $Payload.UpdateBeforeMerge -ContinueOnConflict ([bool]$Payload['ContinueOnConflict']) }
            }
        }).AddArgument($script:CorePath).AddArgument($script:Queue).AddArgument($progressQueue).AddArgument($Kind).AddArgument($Payload)
        return @{ Shell = $ps; Handle = $ps.BeginInvoke(); Kind = $Kind; Payload = $Payload; ProgressQueue = $progressQueue; Progress = $null }
    } catch {
        $ps.Dispose()
        throw
    }
}
function Start-Operation([string]$Kind, $Payload) {
    $script:Job = New-OperationJob $Kind $Payload
    Set-Busy $true
    if ($null -ne $script:Job.ProgressQueue) {
        $mergeProgressLabel.Text = '正在准备操作…'
        $mergeProgressBar.Style = 'Continuous'
        $mergeProgressBar.Value = 0
        $mergePercentLabel.Text = '0%'
        $mergeProgressBar.Show()
        $mergePercentLabel.Show()
        $layout.RowStyles[7].Height = 26
    }
}
function Render-Analysis {
    $grid.Rows.Clear()
    foreach ($row in $script:Analysis.Rows) {
        $idx = $grid.Rows.Add(($row.Blocked -eq ''), $row.Path, ($row.Revisions -join ','), $row.Count, $(if ($row.Blocked) { $row.Blocked } else { $row.Status }))
        if ($row.Blocked) { $grid.Rows[$idx].Cells[0].ReadOnly = $true; $grid.Rows[$idx].DefaultCellStyle.ForeColor = [Drawing.Color]::Firebrick }
    }
    $unmatched.Text = (@($script:Analysis.Unmatched | ForEach-Object { "r$($_.Revision) [$($_.Action)] $(if ($_.Path) { $_.Path } else { '(主干根目录)' })" }) -join "`r`n")
    foreach ($warning in $script:Analysis.Warnings) { Add-Log $warning }
}

$form = New-Object Windows.Forms.Form
$form.Text = 'SVN 按模块批量合并'
$form.Size = New-Object Drawing.Size(1100, 830)
$form.MinimumSize = New-Object Drawing.Size(900, 700)
$form.StartPosition = 'CenterScreen'
$form.Font = $script:UiFont
$layout = New-Object Windows.Forms.TableLayoutPanel
$layout.Dock = 'Fill'; $layout.Padding = New-Object Windows.Forms.Padding(10)
$layout.ColumnCount = 1; $layout.RowCount = 9
foreach ($height in @(140, 72, 30, 0, 28, 100, 35, 0)) {
    $style = New-Object Windows.Forms.RowStyle
    if ($height) { $style.SizeType = 'Absolute'; $style.Height = $height } else { $style.SizeType = 'Percent'; $style.Height = 50 }
    [void]$layout.RowStyles.Add($style)
}
$form.Controls.Add($layout)
$layout.RowStyles[0].SizeType = 'AutoSize'
$layout.RowStyles.Insert(7, [Windows.Forms.RowStyle]::new('Absolute', 0))
$inputs = New-Object Windows.Forms.TableLayoutPanel
$inputs.Dock = 'Fill'; $inputs.ColumnCount = 4; $inputs.RowCount = 4
$inputs.AutoSize = $true; $inputs.AutoSizeMode = 'GrowAndShrink'
for ($i = 0; $i -lt 4; $i++) { [void]$inputs.RowStyles.Add((New-Object Windows.Forms.RowStyle('AutoSize'))) }
[void]$inputs.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Absolute', 115)))
[void]$inputs.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent', 100)))
[void]$inputs.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Absolute', 65)))
[void]$inputs.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Absolute', 125)))
$trunk = New-Object Windows.Forms.TextBox; $branch = New-Object Windows.Forms.TextBox; $revisions = New-Object Windows.Forms.TextBox
$direction = New-Object Windows.Forms.ComboBox; $direction.DropDownStyle = 'DropDownList'; [void]$direction.Items.AddRange(@('主干 → 分支', '分支 → 主干')); $direction.SelectedIndex = 0
$browseTrunk = New-Object Windows.Forms.Button; $browseTrunk.Text = '浏览'
$browseBranch = New-Object Windows.Forms.Button; $browseBranch.Text = '浏览'
$infoTrunk = New-Object Windows.Forms.Button; $infoTrunk.Text = '工作空间信息'
$infoBranch = New-Object Windows.Forms.Button; $infoBranch.Text = '工作空间信息'
$workingLabel = New-Object Windows.Forms.Label; $workingLabel.Text = '主干目录'; $workingLabel.AutoSize = $true
$sourceLabel = New-Object Windows.Forms.Label; $sourceLabel.Text = '分支目录'; $sourceLabel.AutoSize = $true
$revisionLabel = New-Object Windows.Forms.Label; $revisionLabel.Text = 'Revision'; $revisionLabel.AutoSize = $true
$labels = @($workingLabel, $sourceLabel, $revisionLabel)
$boxes = @($trunk, $branch, $revisions)
for ($i = 0; $i -lt 3; $i++) {
    $label = $labels[$i]; $label.Anchor = 'Left'
    $inputs.Controls.Add($label, 0, ($i + 1)); $boxes[$i].Dock = 'Fill'; $inputs.Controls.Add($boxes[$i], 1, ($i + 1))
}
foreach ($b in @($browseTrunk,$browseBranch,$infoTrunk,$infoBranch)) { $b.Dock = 'Fill' }
$inputs.Controls.Add($browseTrunk, 2, 1); $inputs.Controls.Add($browseBranch, 2, 2)
$inputs.Controls.Add($infoTrunk, 3, 1); $inputs.Controls.Add($infoBranch, 3, 2)
$example = New-Object Windows.Forms.Label; $example.Text = '例：123,125-130'; $example.AutoSize = $true; $inputs.Controls.Add($example, 2, 3); $inputs.SetColumnSpan($example, 2)
$layout.Controls.Add($inputs, 0, 0)
$directionPanel = New-Object Windows.Forms.FlowLayoutPanel
$directionPanel.Dock = 'Fill'; $directionPanel.AutoSize = $true; $directionPanel.AutoSizeMode = 'GrowAndShrink'
$directionPanel.WrapContents = $false; $directionPanel.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 4)
$directionCaption = New-Object Windows.Forms.Label; $directionCaption.Text = '合并方向：'; $directionCaption.AutoSize = $true; $directionCaption.Margin = New-Object Windows.Forms.Padding(0, 6, 4, 0)
$direction.Width = 150; $directionPanel.Controls.AddRange(@($directionCaption, $direction)); $inputs.Controls.Add($directionPanel, 0, 0); $inputs.SetColumnSpan($directionPanel, 4)
$listCaption = New-Object Windows.Forms.Label; $listCaption.Text = '当前清单：'; $listCaption.AutoSize = $true; $listCaption.Margin = New-Object Windows.Forms.Padding(15,6,4,0)
$moduleSelector = New-Object Windows.Forms.ComboBox; $moduleSelector.DropDownStyle = 'DropDownList'; $moduleSelector.Width = 220
$directionPanel.Controls.AddRange(@($listCaption,$moduleSelector))
$directionPanel.Add_Layout({
    # ComboBox preferred height can be smaller than its actual native height.
    # Include actual bounds and margins when sizing the first input row.
    $requiredHeight = 0
    foreach ($child in $directionPanel.Controls) { $requiredHeight = [Math]::Max($requiredHeight, $child.Height + $child.Margin.Vertical) }
    if ($directionPanel.MinimumSize.Height -ne $requiredHeight) { $directionPanel.MinimumSize = New-Object Drawing.Size(0, $requiredHeight) }
})
$buttons = New-Object Windows.Forms.FlowLayoutPanel; $buttons.Dock = 'Fill'
$analyze = New-Object Windows.Forms.Button; $analyze.Text = '分析'
$chooseVersions = New-Object Windows.Forms.Button; $chooseVersions.Text = '选择版本'; $chooseVersions.Width = 90
$preview = New-Object Windows.Forms.Button; $preview.Text = '预演'; $preview.Enabled = $false
$merge = New-Object Windows.Forms.Button; $merge.Text = '合并'; $merge.Enabled = $false
$commitTrunk = New-Object Windows.Forms.Button; $commitTrunk.Text = '提交主干'; $commitTrunk.Width = 90
$commitBranch = New-Object Windows.Forms.Button; $commitBranch.Text = '提交分支'; $commitBranch.Width = 90
$commitAndSync = New-Object Windows.Forms.Button; $commitAndSync.Text = '同步提交'; $commitAndSync.Width = 90
$editModules = New-Object Windows.Forms.Button; $editModules.Text = '模块清单'; $editModules.Width = 140
foreach ($b in @($chooseVersions, $analyze, $preview, $merge, $commitTrunk, $commitBranch, $commitAndSync, $editModules)) { $b.Height = 30; $buttons.Controls.Add($b) }
$buttons.SetFlowBreak($editModules, $true)
$layout.Controls.Add($buttons, 0, 1)
$propertyModeLabel = New-Object Windows.Forms.Label
$propertyModeLabel.Text = '属性合并'; $propertyModeLabel.AutoSize = $true
$propertyModeLabel.Margin = New-Object Windows.Forms.Padding(8, 8, 4, 0)
$propertyModeIds = @($script:PropertyMergeModeLabels.Keys)
$propertyMode = New-Object Windows.Forms.ComboBox
$propertyMode.DropDownStyle = 'DropDownList'; $propertyMode.Width = 125
$propertyMode.AccessibleName = $propertyModeLabel.Text
$propertyMode.Margin = New-Object Windows.Forms.Padding(0, 4, 0, 0)
$propertyMode.Items.AddRange(@($script:PropertyMergeModeLabels.Values))
$propertyMode.SelectedIndex = 0
$buttons.Controls.AddRange(@($propertyModeLabel, $propertyMode))
$allowLocal = New-Object Windows.Forms.CheckBox
$allowLocal.Text = '允许保留本地改动继续合并'; $allowLocal.AutoSize = $true
$allowLocal.Margin = New-Object Windows.Forms.Padding(8, 8, 0, 0)
$buttons.Controls.Add($allowLocal)
$updateBeforeMerge = New-Object Windows.Forms.CheckBox
$updateBeforeMerge.Text = '合并前更新'; $updateBeforeMerge.AutoSize = $true
$updateBeforeMerge.Margin = New-Object Windows.Forms.Padding(8, 8, 0, 0)
$buttons.Controls.Add($updateBeforeMerge)
$continueOnConflict = New-Object Windows.Forms.CheckBox
$continueOnConflict.Text = '遇到合并冲突时继续'; $continueOnConflict.AutoSize = $true
$continueOnConflict.Margin = New-Object Windows.Forms.Padding(8, 8, 0, 0)
$buttons.Controls.Add($continueOnConflict)
$hint = New-Object Windows.Forms.Label; $hint.Text = '勾选要同步的模块。红色项需调整模块配置后重新分析；跨模块复制/移动关联见日志。'; $hint.Dock = 'Fill'; $layout.Controls.Add($hint, 0, 2)
$grid = New-Object Windows.Forms.DataGridView
$grid.Dock = 'Fill'; $grid.AllowUserToAddRows = $false; $grid.AllowUserToDeleteRows = $false; $grid.RowHeadersVisible = $false; $grid.AutoSizeColumnsMode = 'Fill'
$check = New-Object Windows.Forms.DataGridViewCheckBoxColumn; $check.HeaderText = '选择'; $check.FillWeight = 30; [void]$grid.Columns.Add($check)
foreach ($title in @('模块相对路径', '关联 revision', '改动数量', '状态')) {
    $column = New-Object Windows.Forms.DataGridViewTextBoxColumn; $column.HeaderText = $title; $column.ReadOnly = $true
    [void]$grid.Columns.Add($column)
}
$grid.Columns[3].FillWeight = 40
$grid.Add_CellFormatting({
    param($sender, $eventArgs)
    if ($eventArgs.ColumnIndex -eq 4 -and [string]$eventArgs.Value -eq '合并完成') {
        $eventArgs.CellStyle.ForeColor = [Drawing.Color]::Green
        $eventArgs.CellStyle.SelectionForeColor = [Drawing.Color]::LightGreen
    }
})
$layout.Controls.Add($grid, 0, 3)
$exclude = New-Object Windows.Forms.CheckBox; $exclude.Text = '明确排除以下未匹配路径（否则请补充模块并重新分析）'; $exclude.Dock = 'Fill'; $layout.Controls.Add($exclude, 0, 4)
$unmatched = New-Object Windows.Forms.TextBox; $unmatched.Multiline = $true; $unmatched.ReadOnly = $true; $unmatched.ScrollBars = 'Both'; $unmatched.Dock = 'Fill'; $layout.Controls.Add($unmatched, 0, 5)
$logLabel = New-Object Windows.Forms.Label; $logLabel.Text = '执行日志与结果摘要（不自动更新、提交或回滚；需提前通过 TortoiseSVN 完成认证）'; $logLabel.Dock = 'Fill'; $layout.Controls.Add($logLabel, 0, 6)
$mergeProgress = New-Object Windows.Forms.Panel
$mergeProgress.Dock = 'Fill'
$mergeProgressLabel = New-Object Windows.Forms.Label
$mergeProgressLabel.Dock = 'Fill'
$mergeProgressLabel.AutoEllipsis = $true
$mergeProgressLabel.TextAlign = 'MiddleLeft'
$mergeProgressBar = New-Object Windows.Forms.ProgressBar
$mergeProgressBar.Dock = 'Right'
$mergeProgressBar.Width = 160
$mergeProgressBar.Visible = $false
$mergeProgressBar.AccessibleName = '预演与合并进度'
$mergePercentLabel = New-Object Windows.Forms.Label
$mergePercentLabel.Dock = 'Right'
$mergePercentLabel.Width = 48
$mergePercentLabel.TextAlign = 'MiddleRight'
$mergePercentLabel.Visible = $false
$mergePercentLabel.AccessibleName = '合并进度百分比'
$mergeProgress.Controls.AddRange(@($mergeProgressLabel, $mergeProgressBar, $mergePercentLabel))
$layout.Controls.Add($mergeProgress, 0, 7)
$log = New-Object Windows.Forms.RichTextBox; $log.DetectUrls = $false; $log.Multiline = $true; $log.ReadOnly = $true; $log.ScrollBars = 'Both'; $log.WordWrap = $false; $log.Dock = 'Fill'; $layout.Controls.Add($log, 0, 8)

if (Test-Path -LiteralPath $script:ConfigPath) {
    try {
        $settings = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (!$settings.PSObject.Properties['SchemaVersion'] -or $settings.SchemaVersion -ne $script:Settings.SchemaVersion) {
            Copy-Item -LiteralPath $script:ConfigPath -Destination ($script:ConfigPath + '.legacy-' + [Guid]::NewGuid().ToString('N') + '.bak') -ErrorAction Stop
        }
        $script:Settings = Convert-WorkspaceSettings $settings
        $script:Modules = @(Get-ModulePaths $script:Settings.Modules)
    } catch { Add-Log "配置读取失败，使用默认模块：$($_.Exception.Message)" }
}
$trunk.Text = $script:Settings.TrunkWorkingCopy; $branch.Text = $script:Settings.BranchWorkingCopy
Refresh-ModuleSelector
$moduleSelector.Add_SelectedIndexChanged({
    if ($script:LoadingLists -or $moduleSelector.SelectedIndex -lt 0) { return }
    try {
        Save-Settings
        $candidate = $script:Settings.Clone()
        $list = $candidate.ModuleLists[$moduleSelector.SelectedIndex]
        $candidate.ActiveModuleListId = $list.Id; $candidate.Modules = @($list.Paths)
        Write-SettingsFile $candidate
        $script:Settings = $candidate; $script:Modules = @($list.Paths)
        Invalidate-Analysis
    } catch { Refresh-ModuleSelector; Show-Error $_.Exception.Message }
})
Load-Direction '主干 → 分支'
if (Test-Path -LiteralPath $script:ConfigPath) { Save-Settings }
$direction.Add_SelectedValueChanged({
    if ($script:LoadingDirection) { return }
    $old = $script:CurrentDirection
    $new = [string]$direction.SelectedItem
    if (!$new -or $new -eq $old) { return }
    Save-Settings $old
    $script:CurrentDirection = $new
    Load-Direction $new
})
# Attach after loading so restoring one option cannot overwrite the other.
$saveOption = {
    if ($script:LoadingDirection) { return }
    try { Save-Settings } catch { Add-Log "选项保存失败：$($_.Exception.Message)"; Show-Error $_.Exception.Message }
}
foreach ($option in @($allowLocal, $updateBeforeMerge, $continueOnConflict)) {
    $option.Add_CheckedChanged($saveOption)
}
$propertyMode.Add_SelectedIndexChanged($saveOption)
foreach ($box in $boxes) { $box.Add_TextChanged({ Invalidate-Analysis }) }
foreach ($box in $boxes) { $box.Add_Leave({ try { Save-Settings } catch { Show-Error $_.Exception.Message } }) }
function Select-Workspace($Box) {
    $dialog = New-Object Windows.Forms.FolderBrowserDialog
    $dialog.Description = '选择与模块清单对应的工作空间目录'; $dialog.SelectedPath = $Box.Text
    try { if ($dialog.ShowDialog($form) -eq 'OK') { $Box.Text = $dialog.SelectedPath; Save-Settings } } catch { Show-Error $_.Exception.Message } finally { $dialog.Dispose() }
}
$browseTrunk.Add_Click({ Select-Workspace $trunk })
$browseBranch.Add_Click({ Select-Workspace $branch })
$infoTrunk.Add_Click({ Start-Operation 'info' @{ Path = $trunk.Text } })
$infoBranch.Add_Click({ Start-Operation 'info' @{ Path = $branch.Text } })
$editModules.Add_Click({ Show-ModuleListManager })
$commitTrunk.Add_Click({ Start-Operation 'commit-workspace' @{ Path = $trunk.Text.Trim(); Modules = @($script:Modules); Name = '主干'; ListName = $moduleSelector.Text } })
$commitBranch.Add_Click({ Start-Operation 'commit-workspace' @{ Path = $branch.Text.Trim(); Modules = @($script:Modules); Name = '分支'; ListName = $moduleSelector.Text } })
$commitAndSync.Add_Click({
    $options = $script:Settings.Directions['主干 → 分支']
    if ($script:CurrentDirection -eq '主干 → 分支') {
        $options = @{ AllowLocalChanges = $allowLocal.Checked; PropertyMergeMode = $propertyModeIds[$propertyMode.SelectedIndex]; UpdateBeforeMerge = $updateBeforeMerge.Checked; ContinueOnConflict = $continueOnConflict.Checked }
    }
    Start-Operation 'sync-review' @{
        Trunk = $trunk.Text.Trim(); Branch = $branch.Text.Trim(); Modules = @($script:Modules); ListName = $moduleSelector.Text
        AllowLocalChanges = $options.AllowLocalChanges; PropertyMergeMode = $options.PropertyMergeMode; UpdateBeforeMerge = $options.UpdateBeforeMerge
        ContinueOnConflict = [bool]$options.ContinueOnConflict
    }
})
$analyze.Add_Click({
    try {
        if ([string]::IsNullOrWhiteSpace($revisions.Text)) {
            [void](Show-UiMessage $form '请先选择或输入要合并的版本号。可点击「选择版本」查看并勾选提交记录。' '请选择版本')
            [void]$chooseVersions.Focus()
            return
        }
        Invalidate-Analysis
        # Validate input on the UI thread so an expected input error never enters
        # the background completion loop (and cannot be reported repeatedly).
        [void](Get-Revisions $revisions.Text)
        Save-Settings
        Start-Operation 'analyze' @{ Direction = [string]$direction.SelectedItem; Trunk = $trunk.Text.Trim(); Branch = $branch.Text.Trim(); Revisions = $revisions.Text; Modules = @($script:Modules) }
    } catch { Show-Error $_.Exception.Message }
})
$chooseVersions.Add_Click({ Start-Operation 'versions' @{ Trunk = $trunk.Text.Trim(); Branch = $branch.Text.Trim(); Direction = [string]$direction.SelectedItem } })
function Show-VersionPicker($entries) {
    try {
        Set-Busy $true
        $dialog = New-Object Windows.Forms.Form
        $dialog.Font = $script:UiFont
        $dialog.Text = '选择 SVN 版本'; $dialog.Size = New-Object Drawing.Size(980, 620); $dialog.StartPosition = 'CenterParent'; $dialog.MinimizeBox = $false
        $dialog.MinimumSize = New-Object Drawing.Size(800, 400)
        $pickerLayout = New-Object Windows.Forms.TableLayoutPanel
        $pickerLayout.Dock = 'Fill'; $pickerLayout.ColumnCount = 1; $pickerLayout.RowCount = 3
        [void]$pickerLayout.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent', 100)))
        [void]$pickerLayout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute', 38)))
        [void]$pickerLayout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent', 100)))
        [void]$pickerLayout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute', 42)))
        $dialog.Controls.Add($pickerLayout)
        $top = New-Object Windows.Forms.Panel; $top.Dock = 'Top'; $top.Height = 38
        $filterLabel = New-Object Windows.Forms.Label; $filterLabel.Text = '筛选：'; $filterLabel.AutoSize = $true; $filterLabel.Location = New-Object Drawing.Point(8, 11)
        $filter = New-Object Windows.Forms.TextBox; $filter.Location = New-Object Drawing.Point(55, 7); $filter.Width = 430
        $tip = New-Object Windows.Forms.Label; $tip.Text = '可按 revision、作者或提交说明筛选'; $tip.AutoSize = $true; $tip.Location = New-Object Drawing.Point(500, 11)
        $top.Controls.AddRange(@($filterLabel, $filter, $tip)); $top.Dock = 'Fill'; $top.Margin = New-Object Windows.Forms.Padding(0); $pickerLayout.Controls.Add($top, 0, 0)
        $list = New-Object Windows.Forms.DataGridView; $list.Dock = 'Fill'; $list.AllowUserToAddRows = $false; $list.RowHeadersVisible = $false; $list.ColumnHeadersVisible = $true; $list.ColumnHeadersHeightSizeMode = 'DisableResizing'; $list.ColumnHeadersHeight = 28; $list.AutoSizeColumnsMode = 'None'; $list.AllowUserToResizeColumns = $true; $list.SelectionMode = 'FullRowSelect'; $list.MultiSelect = $true
        $checkCol = New-Object Windows.Forms.DataGridViewCheckBoxColumn; $checkCol.HeaderText = '选择'; $checkCol.FillWeight = 28; [void]$list.Columns.Add($checkCol)
        foreach ($title in @('Revision', '作者', '时间', '提交说明')) { $col = New-Object Windows.Forms.DataGridViewTextBoxColumn; $col.HeaderText = $title; $col.ReadOnly = $true; [void]$list.Columns.Add($col) }
        $list.Columns[0].Width = 55; $list.Columns[1].Width = 90; $list.Columns[2].Width = 120; $list.Columns[3].Width = 155; $list.Columns[4].Width = 520
        $list.Margin = New-Object Windows.Forms.Padding(0); $pickerLayout.Controls.Add($list, 0, 1)
        $bottom = New-Object Windows.Forms.FlowLayoutPanel; $bottom.Dock = 'Bottom'; $bottom.Height = 42; $bottom.FlowDirection = 'RightToLeft'
        $ok = New-Object Windows.Forms.Button; $ok.Text = '确定'; $ok.Width = 85
        $cancel = New-Object Windows.Forms.Button; $cancel.Text = '取消'; $cancel.Width = 85; $cancel.DialogResult = 'Cancel'
        $bottom.Controls.AddRange(@($ok, $cancel)); $bottom.Dock = 'Fill'; $bottom.Margin = New-Object Windows.Forms.Padding(0); $pickerLayout.Controls.Add($bottom, 0, 2); $dialog.CancelButton = $cancel
        $render = {
            $list.Rows.Clear(); $needle = $filter.Text.Trim()
            foreach ($entry in $entries) {
                if ($needle -and "$($entry.Revision) $($entry.Author) $($entry.Message)" -notlike "*$needle*") { continue }
                $i = $list.Rows.Add($false, $entry.Revision, $entry.Author, $entry.Date, $entry.Message.Replace("`r", ' ').Replace("`n", ' ')); $list.Rows[$i].Tag = $entry
            }
        }
        $filter.Add_TextChanged($render); & $render
        $list.Add_CellDoubleClick({ param($sender, $eventArgs); if ($eventArgs.RowIndex -ge 0) { $list.Rows[$eventArgs.RowIndex].Cells[0].Value = $true } })
        $ok.Add_Click({
            $selected = @($list.Rows | Where-Object { $_.Cells[0].Value -eq $true } | ForEach-Object { [long]$_.Cells[1].Value } | Sort-Object -Unique)
            if (!$selected.Count) { Show-Error '请至少选择一个版本。'; return }
            $revisions.Text = $selected -join ','; Invalidate-Analysis; $dialog.DialogResult = 'OK'; $dialog.Close()
        })
        [void]$dialog.ShowDialog($form); $dialog.Dispose()
    } catch { Show-Error $_.Exception.Message }
    finally { Set-Busy $false }
}
function Start-SelectedMerge([string]$Kind) {
    try {
        [void]$grid.EndEdit()
        $selected = @($grid.Rows | Where-Object { $_.Cells[0].Value -eq $true } | ForEach-Object { [string]$_.Cells[1].Value })
        if (!$selected.Count) { throw '请至少勾选一个模块。' }
        if ($script:Analysis.Unmatched.Count -and !$exclude.Checked) { throw '请补充模块，或勾选明确排除未匹配路径。' }
        $summary = "清单：$($moduleSelector.Text)`r`n" + ($selected -join "`r`n")
        if ($script:Analysis.Warnings.Count) { $summary += "`r`n`r`n" + ($script:Analysis.Warnings -join "`r`n") }
        if ($Kind -eq 'merge' -and (Show-UiMessage $form "将合并以下模块：`r`n$summary`r`n`r`n结果留在本地，不自动提交。" '确认合并范围' 'OKCancel') -ne 'OK') { return }
        Start-Operation $Kind @{ Analysis = $script:Analysis; Selected = $selected; Exclude = $exclude.Checked; AllowLocalChanges = $allowLocal.Checked; PropertyMergeMode = $propertyModeIds[$propertyMode.SelectedIndex]; DryRun = ($Kind -eq 'preview'); UpdateBeforeMerge = $updateBeforeMerge.Checked; ContinueOnConflict = $continueOnConflict.Checked }
    } catch { Show-Error $_.Exception.Message }
}
$preview.Add_Click({ Start-SelectedMerge 'preview' }); $merge.Add_Click({ Start-SelectedMerge 'merge' })
$timer = New-Object Windows.Forms.Timer; $timer.Interval = 150
$timer.Add_Tick({
    $message = ''
    while ($script:Queue.TryDequeue([ref]$message)) { Add-Log $message }
    if ($script:Job -and $null -ne $script:Job.ProgressQueue) {
        Update-OperationProgress $script:Job $mergeProgressLabel $mergeProgressBar $mergePercentLabel
    }
    if ($script:Job -and $script:Job.Handle.IsCompleted) {
        $job = $script:Job
        # Clear the shared handle before showing any dialog. MessageBox runs a
        # nested UI message loop, so leaving this set allows Timer ticks to
        # re-enter the same completed job and create a dialog storm.
        $script:Job = $null
        if ($null -ne $job.ProgressQueue) {
            Update-OperationProgress $job $mergeProgressLabel $mergeProgressBar $mergePercentLabel
        }
        try {
            $result = @($job.Shell.EndInvoke($job.Handle))
            if ($job.Shell.HadErrors) { throw ($job.Shell.Streams.Error | Out-String) }
            switch ($job.Kind) {
                'update-module' {
                    $mergeProgressLabel.Text = '更新完成'
                    Invalidate-Analysis
                    Add-Log '更新完成，请重新分析并选择尚未完成的模块。'
                }
                'info' {
                    $info = $result[-1]
                    $popup = New-Object Windows.Forms.Form; $popup.Text = '工作空间信息'; $popup.Size = New-Object Drawing.Size(800, 400); $popup.StartPosition = 'CenterParent'
                    $popup.Font = $script:UiFont
                    $details = New-Object Windows.Forms.TextBox; $details.Multiline = $true; $details.ReadOnly = $true; $details.Dock = 'Fill'; $details.ScrollBars = 'Both'; $details.WordWrap = $false
                    $details.Text = "本地路径：$($info.Path)`r`nURL：$($info.Url)`r`n仓库根 URL：$($info.Root)`r`nUUID：$($info.Uuid)`r`n目录节点版本号：$($info.Revision)`r`n最后修改版本号：$($info.LastRevision)`r`n作者：$($info.Author)`r`n时间（SVN 原始 UTC）：$($info.Date)`r`n`r`n目录节点版本号不代表所有子文件的版本。"
                    $popup.Controls.Add($details); try { [void]$popup.ShowDialog($form) } finally { $popup.Dispose() }
                }
                'versions' { Show-VersionPicker $result }
                'sync-review' {
                    $sync = Show-SyncCommitReview $job.Payload $result[-1]
                    if (!$sync) { break }
                    Invalidate-Analysis
                    if ($sync.Analysis -and $script:CurrentDirection -eq '主干 → 分支') {
                        $revisions.Text = [string]$sync.Revision
                        $script:Analysis = $sync.Analysis
                        Render-Analysis
                    }
                    if ($sync.Error) { Show-Error $sync.Error }
                    elseif ($sync.ConflictPaths.Count) {
                        $summary = "主干 r$($sync.Revision) 已提交。分支剩余 $($sync.ConflictPaths.Count) 处合并冲突，请在 TortoiseSVN 中解决后提交分支。"
                        [void](Show-UiMessage $form ($summary + [Environment]::NewLine + [Environment]::NewLine +
                            ($sync.ConflictPaths -join [Environment]::NewLine)) '分支有冲突待处理')
                    }
                    elseif ($sync.ChangedModules.Count) {
                        Add-Log "主干 r$($sync.Revision) 已同步，正在打开分支提交窗口。"
                        if ($job.Payload.AllowLocalChanges) { Add-Log '分支提交窗口可能同时列出已有本地改动，请核对提交范围。' }
                        Start-Operation 'sync-branch-dialog' @{ Path = $job.Payload.Branch; Modules = @($sync.ChangedModules); Message = $sync.Message }
                    }
                }
                'sync-branch-dialog' { Add-Log '分支提交窗口已关闭。' }
                'commit-workspace' {
                    $paths = @(Open-ModuleCommit $job.Payload.Path $job.Payload.Modules)
                    Add-Log ("已打开提交$($job.Payload.Name)窗口，清单：$($job.Payload.ListName)`r`n" + ($paths -join "`r`n"))
                }
                'analyze' { $script:Analysis = $result[-1]; Render-Analysis; Add-Log "分析完成：$($script:Analysis.Rows.Count) 个相关模块，$($script:Analysis.Unmatched.Count) 条未匹配改动。" }
                default {
                    $script:Analysis = $result[-1].Analysis
                    if ($result[-1].ConflictPaths.Count) {
                        $mergeProgressBar.Hide()
                        $mergePercentLabel.Hide()
                    }
                    if ($result[-1].Error) {
                        $mergeProgressLabel.Text = "操作停止 · $($mergeProgressLabel.Text)"
                    } elseif ($result[-1].ConflictPaths.Count) {
                        $count = $result[-1].ConflictPaths.Count
                        $mergeProgressLabel.Text = if ($job.Payload.DryRun) { "预演完成 · 发现 $count 处冲突" } else { "合并已执行 · $count 处冲突待处理" }
                    } elseif ($result[-1].ChangeCheckFailed) {
                        $mergeProgressLabel.Text = '合并已执行 · 改动范围待核对，详见日志'
                    }
                    foreach ($r in $grid.Rows) {
                        $entry = $script:Analysis.Rows | Where-Object { $_.Path -ceq $r.Cells[1].Value }
                        if (!$entry.Blocked) { $r.Cells[4].Value = $entry.Status }
                    }
                    if ($result[-1].UpdateModule) {
                        $module = $result[-1].UpdateModule
                        $answer = Show-UpdateChoice $module
                        if ($answer -eq 'Yes') { Start-Operation 'update-module' @{ Analysis = $script:Analysis; Module = $module } }
                        if ($answer -eq 'Retry') {
                            $resume = $job.Payload.Clone()
                            $resume.Analysis = $script:Analysis; $resume.Module = $module
                            Start-Operation 'update-merge' $resume
                        }
                    } elseif ($result[-1].Error) { Show-Error $result[-1].Error }
                }
            }
        } catch {
            if ($null -ne $job.ProgressQueue) { $mergeProgressLabel.Text = "操作停止 · $($mergeProgressLabel.Text)" }
            Add-Log $_.Exception.Message
            Show-Error $_.Exception.Message
        }
        finally { $job.Shell.Dispose(); Set-Busy ($null -ne $script:Job) }
    }
})
$form.Add_FormClosing({ param($sender, $eventArgs)
    if ($script:Job) { $eventArgs.Cancel = $true; [void](Show-UiMessage $form 'SVN 操作进行中，请等待结束后关闭窗口。' '操作进行中') }
    else { try { Save-Settings } catch { $eventArgs.Cancel = $true; Show-Error $_.Exception.Message } }
})
$timer.Start()
try { [void]$form.ShowDialog() } finally { $timer.Stop(); $timer.Dispose(); $form.Dispose() }
