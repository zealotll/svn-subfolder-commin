. "$PSScriptRoot\Commit.Review.Actions.ps1"

function Show-SyncCommitReview($Request, $Review) {
    $dialog = New-Object Windows.Forms.Form
    $dialog.Font = $script:UiFont
    $dialog.Text = '同步提交'
    $dialog.KeyPreview = $true
    $dialog.StartPosition = 'CenterParent'
    $dialog.ClientSize = New-Object Drawing.Size(900, 580)
    $dialog.MinimumSize = New-Object Drawing.Size(720, 500)
    $initialWindowState = $script:Settings.SyncCommitWindowState
    $dialog.WindowState = $initialWindowState
    $layout = New-Object Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'
    $layout.Padding = New-Object Windows.Forms.Padding(10)
    $layout.ColumnCount = 1
    $layout.RowCount = 3
    foreach ($height in @(136, 0, 54)) {
        $style = if ($height) { New-Object Windows.Forms.RowStyle('Absolute', $height) } else { New-Object Windows.Forms.RowStyle('Percent', 100) }
        [void]$layout.RowStyles.Add($style)
    }
    $dialog.Controls.Add($layout)

    $instructions = "清单：$($Request.ListName)`r`n主干：$($Request.Trunk)`r`n分支：$($Request.Branch)`r`n右键文件可管理 SVN 分组，点击组标题可折叠。移动、复制等关联改动仍一并勾选。`r`n新文件显示为「未添加」，执行 SVN 添加后按 F5 即可勾选。"
    $emptyReview = '当前清单内没有可提交的主干改动。'

    $changes = New-SyncCommitChangesList $Review.Groups $Review.Unversioned $script:Settings.SyncCommitColumnWidths $Review.Changelists
    $initialWidths = @($changes.Columns | ForEach-Object Width)
    $layout.Controls.Add($changes, 0, 1)
    $state = @{
        List = $changes; Context = $Review.Context; Job = $null; Process = $null
        CanSubmit = ($Review.Groups.Count -gt 0); NeedsRefresh = $false
    }
    $lineStats = @{ List = $changes; StartedList = $null; Job = $null }
    $lineStatsCore = $script:CorePath
    $lineStatsTimer = New-Object Windows.Forms.Timer
    $lineStatsTimer.Interval = 150
    $lineStatsTimer.Add_Tick({
        param($sender, $eventArgs)
        $job = $lineStats.Job
        if ($job) {
            if (!$job.Handle.IsCompleted) { return }
            $lineStats.Job = $null
            try {
                $result = @($job.Shell.EndInvoke($job.Handle))[-1]
                if ($job.List -eq $lineStats.List) {
                    if ($job.Shell.HadErrors) { throw '读取差异失败。' }
                    Set-SyncCommitLineChanges $job.List $result.Values
                    if ($result.Unavailable) { Add-Log "$($result.Unavailable) 个文件的增删行数暂不可用。" }
                }
            } catch {
                if ($job.List -eq $lineStats.List) {
                    Set-SyncCommitLineChanges $job.List @{}
                    Add-Log "增删行统计失败：$($_.Exception.Message)"
                }
            } finally { $job.Shell.Dispose() }
        }
        if (!$lineStats.List) {
            $sender.Dispose()
            return
        }
        if ($lineStats.StartedList -eq $lineStats.List) {
            $sender.Stop()
            return
        }
        $list = $lineStats.List
        $lineStats.StartedList = $list
        $paths = @(foreach ($item in $list.Items) {
            $entry = $item.Tag.Entry
            if (!$entry.IsDirectory -and $entry.State -ne 'unversioned') { $entry.Path }
        })
        if (!$paths.Count) {
            $sender.Stop()
            return
        }
        $shell = [PowerShell]::Create()
        try {
            [void]$shell.AddScript({
                param($CorePath, $Paths)
                $ErrorActionPreference = 'Stop'
                . $CorePath
                Get-SyncCommitLineChanges $Paths
            }).AddArgument($lineStatsCore).AddArgument($paths)
            $lineStats.Job = @{ Shell = $shell; Handle = $shell.BeginInvoke(); List = $list }
        } catch {
            $shell.Dispose()
            $sender.Stop()
            Set-SyncCommitLineChanges $list @{}
            Add-Log "无法开始统计增删行：$($_.Exception.Message)"
        }
    }.GetNewClosure())
    $dialog.Add_Shown({ $lineStatsTimer.Start() })

    $messageGroup = New-Object Windows.Forms.GroupBox
    $messageGroup.Text = '主干提交说明'
    $messageGroup.Dock = 'Fill'
    $message = New-Object Windows.Forms.TextBox
    $message.Multiline = $true
    $message.ScrollBars = 'Vertical'
    $message.Dock = 'Fill'
    $messageLayout = New-Object Windows.Forms.TableLayoutPanel
    $messageLayout.Dock = 'Fill'
    $messageLayout.ColumnCount = 1
    $messageLayout.RowCount = 2
    [void]$messageLayout.RowStyles.Add([Windows.Forms.RowStyle]::new('AutoSize'))
    [void]$messageLayout.RowStyles.Add([Windows.Forms.RowStyle]::new('Percent', 100))
    $history = New-Object Windows.Forms.Button
    $history.Text = 'Log History'
    $history.AutoSize = $true
    $history.Anchor = 'Right'
    $messageLayout.Controls.Add($history, 0, 0)
    $messageLayout.Controls.Add($message, 0, 1)
    $messageGroup.Controls.Add($messageLayout)
    $layout.Controls.Add($messageGroup, 0, 0)
    $history.Add_Click({
        $selectionStart = $message.SelectionStart
        $selectionLength = $message.SelectionLength
        try {
            $picked = Show-SyncCommitHistory $dialog @(Get-TortoiseCommitHistory $state.Context.Uuid)
            if ($null -ne $picked) { Insert-SyncCommitHistory $message $picked $selectionStart $selectionLength }
        } catch { [void](Show-UiMessage $dialog "读取 Log History 失败：$($_.Exception.Message)" 'Log History') }
    })

    $actions = New-Object Windows.Forms.FlowLayoutPanel
    $actions.Dock = 'Fill'
    $actions.FlowDirection = 'RightToLeft'
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.DialogResult = 'Cancel'
    $submit = New-Object Windows.Forms.Button
    $submit.Text = '确认提交主干'
    $submit.AutoSize = $true
    $submit.Enabled = $Review.Groups.Count -gt 0
    $refresh = New-Object Windows.Forms.Button
    $refresh.Text = '刷新 (F5)'
    $refresh.AutoSize = $true
    $help = New-Object Windows.Forms.Button
    $help.Text = '?'
    $help.Width = 28
    $help.AccessibleName = '同步提交说明'
    $help.Cursor = [Windows.Forms.Cursors]::Help
    $helpTip = New-Object Windows.Forms.ToolTip
    $helpTip.OwnerDraw = $true
    $helpTip.InitialDelay = 300
    $helpTip.AutoPopDelay = 15000
    $helpTip.Add_Popup({
        param($sender, $eventArgs)
        $size = [Windows.Forms.TextRenderer]::MeasureText($instructions, $script:UiFont)
        $eventArgs.ToolTipSize = [Drawing.Size]::new($size.Width + 12, $size.Height + 8)
    })
    $helpTip.Add_Draw({
        param($sender, $eventArgs)
        $eventArgs.DrawBackground()
        $eventArgs.DrawBorder()
        $position = [Drawing.Point]::new($eventArgs.Bounds.X + 6, $eventArgs.Bounds.Y + 4)
        [Windows.Forms.TextRenderer]::DrawText($eventArgs.Graphics, $eventArgs.ToolTipText, $script:UiFont, $position, [Drawing.SystemColors]::InfoText, [Windows.Forms.TextFormatFlags]::NoPrefix)
    })
    $helpTip.SetToolTip($help, $instructions)
    $help.Add_MouseLeave({ $helpTip.Hide($help) })

    $footer = New-Object Windows.Forms.TableLayoutPanel
    $footer.Dock = 'Fill'
    $footer.ColumnCount = 2
    $footer.RowCount = 2
    [void]$footer.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent', 100)))
    [void]$footer.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('AutoSize')))
    [void]$footer.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute', 30)))
    [void]$footer.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent', 100)))
    $fileCounts = New-Object Windows.Forms.Label
    $fileCounts.Dock = 'Fill'
    $fileCounts.TextAlign = 'MiddleLeft'
    $footer.Controls.Add($fileCounts, 0, 0)
    $status = New-Object Windows.Forms.Label
    $status.Dock = 'Fill'
    $status.AutoEllipsis = $true
    $status.TextAlign = 'MiddleLeft'
    $status.AccessibleName = '同步提交状态'
    if (!$Review.Groups.Count) { $status.Text = $emptyReview }
    $statusPanel = New-Object Windows.Forms.Panel
    $statusPanel.Dock = 'Fill'
    $syncProgressBar = New-Object Windows.Forms.ProgressBar
    $syncProgressBar.Dock = 'Right'
    $syncProgressBar.Width = 140
    $syncProgressBar.Visible = $false
    $syncProgressBar.AccessibleName = '同步提交进度'
    $syncPercentLabel = New-Object Windows.Forms.Label
    $syncPercentLabel.Dock = 'Right'
    $syncPercentLabel.Width = 48
    $syncPercentLabel.TextAlign = 'MiddleRight'
    $syncPercentLabel.Visible = $false
    $syncPercentLabel.AccessibleName = '同步提交进度百分比'
    $statusPanel.Controls.AddRange(@($status, $syncProgressBar, $syncPercentLabel))
    $footer.Controls.Add($statusPanel, 0, 1)
    $footer.SetColumnSpan($statusPanel, 2)
    $groupStats = New-Object Windows.Forms.Button
    $groupStats.Text = '分组统计'
    $groupStats.AutoSize = $true
    $actions.AutoSize = $true
    $actions.WrapContents = $false
    $actions.Margin = [Windows.Forms.Padding]::Empty
    $actions.Controls.AddRange(@($cancel, $submit, $refresh, $groupStats, $help))
    $footer.Controls.Add($actions, 1, 0)
    $dialog.CancelButton = $cancel
    $layout.Controls.Add($footer, 0, 2)
    Connect-SyncCommitFileCounts $state.List $fileCounts
    $groupStats.Add_Click({ Show-SyncCommitGroupStats $dialog $state.List })
    $submit.Add_Click({
        if ($state.Job -or $state.Process -or $state.NeedsRefresh) { return }
        $seen = New-Object 'System.Collections.Generic.HashSet[object]'
        $selected = @(foreach ($item in $state.List.CheckedItems) {
            $group = $item.Tag.CommitGroup
            if ($null -ne $group -and $seen.Add($group)) { $group }
        })
        if (!$selected.Count -or [string]::IsNullOrWhiteSpace($message.Text)) {
            [void](Show-UiMessage $dialog '请勾选主干改动并填写提交说明。' '确认提交主干')
            return
        }
        $commitRequest = $Request.Clone()
        $commitRequest.SelectedGroups = $selected
        $commitRequest.Message = $message.Text
        $commitRequest.Context = $state.Context
        try {
            $state.Job = New-OperationJob 'sync-execute' $commitRequest
            & $setBusy $true
            $status.Text = '正在核对主干改动'
            $syncProgressBar.Style = 'Continuous'
            $syncProgressBar.Maximum = 100
            $syncProgressBar.Value = 0
            $syncPercentLabel.Text = '0%'
            $syncProgressBar.Visible = $true
            $syncPercentLabel.Visible = $true
            $timer.Start()
        } catch { Show-Error $_.Exception.Message }
    })
    $timer = New-Object Windows.Forms.Timer
    $timer.Interval = 150
    $setBusy = {
        param([bool]$Busy)
        foreach ($control in @($refresh, $cancel, $groupStats, $state.List, $history)) { $control.Enabled = !$Busy }
        $message.ReadOnly = $Busy
        $submit.Enabled = !$Busy -and $state.CanSubmit -and !$state.NeedsRefresh
    }
    $compare = {
        param($Entry)
        try {
            if (!(Get-SyncCommitFileActions @($Entry)).diff) {
                [void](Show-UiMessage $dialog '此项没有可比较的 BASE 文件。' '与 BASE 比较')
                return
            }
            $process = Start-SyncCommitFileCommand 'diff' @($Entry.Path)
            $process.Dispose()
        } catch { Show-Error $_.Exception.Message }
    }
    $fileAction = {
        param([string]$Command, [object[]]$Entries)
        if ($state.Job -or $state.Process) { return }
        $paths = @($Entries | ForEach-Object Path)
        switch ($Command) {
            'diff' { & $compare $Entries[0] }
            'explore' { Show-SyncCommitInExplorer $paths[0] }
            'shell' {
                $state.NeedsRefresh = $true
                $refresh.PerformClick()
            }
            default {
                $process = Start-SyncCommitFileCommand $Command $paths
                if ($Command -in @('update', 'revert')) {
                    $state.Process = $process
                    $state.NeedsRefresh = $true
                    & $setBusy $true
                    $status.Text = '等待 TortoiseSVN 操作窗口关闭…'
                    $syncProgressBar.Visible = $false
                    $syncPercentLabel.Visible = $false
                    $timer.Start()
                } else { $process.Dispose() }
            }
        }
    }
    $startRefresh = {
        param($GroupChange)
        if ($state.Job -or $state.Process) { return }
        $shell = [PowerShell]::Create()
        try {
            [void]$shell.AddScript({
                param($CorePath, $Request, $GroupChange)
                $ErrorActionPreference = 'Stop'
                . $CorePath
                $changeError = ''
                if ($GroupChange) {
                    try { Set-SyncCommitChangelist $Request $GroupChange.Context $GroupChange.Entries $GroupChange.Name }
                    catch { $changeError = "分组修改未全部完成：$($_.Exception.Message)" }
                }
                try { $review = New-SyncCommitReview $Request }
                catch {
                    if ($changeError) { throw "$changeError`r`n刷新失败：$($_.Exception.Message)" }
                    throw
                }
                [pscustomobject]@{ Review = $review; ChangeError = $changeError }
            }).AddArgument($script:CorePath).AddArgument($Request).AddArgument($GroupChange)
            $state.Job = @{ Shell = $shell; Handle = $shell.BeginInvoke(); Kind = 'refresh' }
            if ($GroupChange) { $state.NeedsRefresh = $true }
            & $setBusy $true
            $syncProgressBar.Visible = $false
            $syncPercentLabel.Visible = $false
            $status.Text = if ($GroupChange) { '正在保存 SVN 分组并刷新列表…' } else { '正在刷新当前模块清单…' }
            $timer.Start()
        } catch {
            $shell.Dispose()
            & $setBusy $false
            Show-Error $_.Exception.Message
        }
    }
    $changeGroup = {
        param([object[]]$Entries, [string]$Name, [bool]$Prompt)
        if ($state.Job -or $state.Process) { return }
        if ($Prompt) {
            $picked = Read-SyncCommitChangelistName $dialog $state.List.Tag $Name
            if ($null -eq $picked) { return }
            $Name = $picked
        }
        $changed = @($Entries | Where-Object { $_.Changelist -cne $Name })
        if ($changed.Count) { & $startRefresh @{ Entries = $changed; Name = $Name; Context = $state.Context } }
    }
    $fileMenu = New-SyncCommitFileMenu $fileAction $changeGroup
    $groupMenu = New-SyncCommitGroupMenu $changeGroup
    Connect-SyncCommitFileMenu $state.List $fileMenu $compare $groupMenu
    $refresh.Add_Click({ & $startRefresh $null })
    $dialog.Add_KeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyData -eq [Windows.Forms.Keys]::F5) {
            $eventArgs.SuppressKeyPress = $true
            $refresh.PerformClick()
        }
    })
    $dialog.Add_FormClosing({ param($sender, $eventArgs) if ($state.Job -or $state.Process) { $eventArgs.Cancel = $true } })
    $timer.Add_Tick({
        if ($state.Process) {
            if (!$state.Process.HasExited) { return }
            $timer.Stop()
            $state.Process.Dispose()
            $state.Process = $null
            & $setBusy $false
            $refresh.PerformClick()
            return
        }
        if (!$state.Job) { return }
        $finished = $state.Job.Handle.IsCompleted
        if ($state.Job.Kind -eq 'sync-execute') {
            Update-OperationProgress $state.Job $status $syncProgressBar $syncPercentLabel
        }
        if (!$finished) { return }
        $timer.Stop()
        $job = $state.Job
        $state.Job = $null
        $lastStatus = $status.Text
        $syncProgressBar.Style = 'Continuous'
        $syncProgressBar.Visible = $false
        $syncPercentLabel.Visible = $false
        $status.Text = ''
        try {
            $result = @($job.Shell.EndInvoke($job.Handle))[-1]
            if ($job.Shell.HadErrors) { throw ($job.Shell.Streams.Error | Out-String) }
            if ($job.Kind -eq 'sync-execute') {
                $dialog.Tag = $result
                $dialog.DialogResult = 'OK'
                return
            }
            $newReview = $result.Review
            if ($newReview.Context.Uuid -cne $state.Context.Uuid -or $newReview.Context.SourceUrl -cne $state.Context.SourceUrl -or
                $newReview.Context.TargetUrl -cne $state.Context.TargetUrl) {
                throw '工作空间的 SVN 地址已变化，请重新打开同步提交窗口。'
            }
            $widths = @($state.List.Columns | ForEach-Object Width)
            $collapsed = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
            foreach ($group in $state.List.Groups) {
                if ($state.List.IsGroupCollapsed($group)) { [void]$collapsed.Add($group.Name) }
            }
            $newList = New-SyncCommitChangesList $newReview.Groups $newReview.Unversioned $widths $newReview.Changelists
            Restore-SyncCommitChecks $state.List $newList
            $layout.SuspendLayout()
            try {
                $layout.Controls.Remove($state.List)
                $state.List.Dispose()
                $state.List = $newList
                $layout.Controls.Add($newList, 0, 1)
                foreach ($group in $newList.Groups) {
                    if ($collapsed.Contains($group.Name)) { $newList.SetGroupCollapsed($group, $true) }
                }
                Connect-SyncCommitFileCounts $newList $fileCounts
                Connect-SyncCommitFileMenu $newList $fileMenu $compare $groupMenu
                $state.Context = $newReview.Context
                $state.CanSubmit = $newReview.Groups.Count -gt 0
                $state.NeedsRefresh = $false
                $lineStats.List = $newList
                $lineStatsTimer.Start()
            } finally { $layout.ResumeLayout() }
            if (!$newReview.Groups.Count) { $status.Text = $emptyReview }
            if ($result.ChangeError) { Show-Error $result.ChangeError }
        } catch {
            $status.Text = if ($job.Kind -eq 'sync-execute') { "主干提交未完成 · $lastStatus" } else { '刷新失败，已保留上一次列表。' }
            if ($job.Kind -eq 'sync-execute') {
                $syncProgressBar.Visible = $true
                $syncPercentLabel.Visible = $true
                Add-Log $_.Exception.Message
            }
            Show-Error $_.Exception.Message
        } finally {
            $job.Shell.Dispose()
            & $setBusy $false
        }
    })
    try {
        if ($dialog.ShowDialog($form) -eq 'OK') { return $dialog.Tag }
    } finally {
        $helpTip.Dispose()
        $fileMenu.Dispose()
        $groupMenu.Dispose()
        $timer.Dispose()
        $lineStats.List = $null
        $lineStats.StartedList = $null
        if (!$lineStats.Job) { $lineStatsTimer.Dispose() }
        if ($state.Job) { $state.Job.Shell.Dispose() }
        if ($state.Process) { $state.Process.Dispose() }
        $widths = @($state.List.Columns | ForEach-Object Width)
        $windowState = [string]$dialog.WindowState
        if ($windowState -ne $initialWindowState -or ($widths -join ',') -ne ($initialWidths -join ',')) {
            $script:Settings.SyncCommitColumnWidths = $widths
            $script:Settings.SyncCommitWindowState = $windowState
            try { Write-SettingsFile $script:Settings }
            catch { Add-Log "无法保存同步提交窗口设置：$($_.Exception.Message)" }
        }
        $dialog.Dispose()
    }
}

function Set-SyncCommitLineChanges($List, [hashtable]$Values) {
    $column = $List.Columns['LineChanges'].Index
    $List.BeginUpdate()
    try {
        foreach ($item in $List.Items) {
            $value = $Values[$item.Tag.Entry.Path]
            $item.SubItems[$column].Text = if ($null -ne $value) { $value } else { '—' }
        }
    } finally { $List.EndUpdate() }
}

function Connect-SyncCommitFileCounts($List, $Label) {
    $total = @($List.Items | Where-Object { !$_.Tag.Entry.IsDirectory }).Count
    $selected = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($item in $List.CheckedItems) {
        if (!$item.Tag.Entry.IsDirectory) { [void]$selected.Add($item.Index) }
    }
    $Label.Text = "文件总计：$total    已选：$($selected.Count)"
    $onChecked = {
        param($sender, $eventArgs)
        if ($eventArgs.Item.Tag.Entry.IsDirectory) { return }
        if ($eventArgs.Item.Checked) {
            [void]$selected.Add($eventArgs.Item.Index)
        } else {
            [void]$selected.Remove($eventArgs.Item.Index)
        }
        $Label.Text = "文件总计：$total    已选：$($selected.Count)"
    }.GetNewClosure()
    $List.Add_ItemChecked($onChecked)
}

function Show-SyncCommitGroupStats($Owner, $List) {
    $counts = New-Object 'System.Collections.Generic.Dictionary[System.Windows.Forms.ListViewGroup,int]'
    foreach ($item in $List.Items) {
        $group = $item.Group
        if (!$counts.ContainsKey($group)) { $counts.Add($group, 0) }
        if (!$item.Tag.Entry.IsDirectory) { $counts[$group]++ }
    }
    if (!$counts.Count) {
        [void](Show-UiMessage $Owner '当前列表为空。' '分组统计')
        return
    }

    $popup = New-Object Windows.Forms.Form
    $popup.Font = $script:UiFont
    $popup.Text = '分组统计'
    $popup.StartPosition = 'CenterParent'
    $popup.ClientSize = New-Object Drawing.Size(480, 340)
    $stats = New-Object Windows.Forms.ListView
    $stats.Dock = 'Fill'
    $stats.View = 'Details'
    $stats.FullRowSelect = $true
    [void]$stats.Columns.Add('分组', 325)
    [void]$stats.Columns.Add('文件数', 100)
    foreach ($group in $List.Groups) {
        if (!$counts.ContainsKey($group)) { continue }
        $name = if ($group.Name) { $group.Name } else { '未分组' }
        $row = $stats.Items.Add($name)
        [void]$row.SubItems.Add([string]$counts[$group])
    }
    $popup.Controls.Add($stats)
    try { [void]$popup.ShowDialog($Owner) } finally { $popup.Dispose() }
}

function Restore-SyncCommitChecks($OldList, $NewList) {
    $previous = @{}
    foreach ($item in $OldList.CheckedItems) {
        $group = $item.Tag.CommitGroup
        if ($null -eq $group) { continue }
        foreach ($entry in $group.Entries) { $previous[$entry.Path] = @{ Entry = $entry; Group = $group } }
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[object]'
    $keep = New-Object 'System.Collections.Generic.HashSet[object]'
    foreach ($item in $NewList.Items) {
        $group = $item.Tag.CommitGroup
        if ($null -eq $group -or !$seen.Add($group)) { continue }
        $entries = $group.Entries
        $oldGroup = $previous[$entries[0].Path]
        if (!$oldGroup -or $oldGroup.Group.Entries.Count -ne $entries.Count) { continue }
        $diff = @($entries | Where-Object {
            $match = $previous[$_.Path]
            !$match -or $match.Group -ne $oldGroup.Group -or $match.Entry.Signature -cne $_.Signature
        })
        if (!$diff.Count) { [void]$keep.Add($group) }
    }
    foreach ($item in $NewList.Items) {
        if ($keep.Contains($item.Tag.CommitGroup)) { $item.Checked = $true }
    }
}

function New-SyncCommitChangesList($Groups, $Unversioned, [object[]]$ColumnWidths = @(), [string[]]$Changelists = @()) {
    Initialize-SyncCommitNativeControls
    $changes = New-Object SvnModuleMerge.CommitChangesList
    # TortoiseSVN stores Modified as a Win32 COLORREF, with RGB(0, 50, 160) as its default.
    $modifiedColorRef = [Microsoft.Win32.Registry]::GetValue('HKEY_CURRENT_USER\Software\TortoiseSVN\Colors', 'Modified', $null)
    $modifiedColor = [Drawing.Color]::FromArgb(0, 50, 160)
    if ($modifiedColorRef -is [int] -and $modifiedColorRef -ge 0 -and $modifiedColorRef -le 0xFFFFFF) {
        $modifiedColor = [Drawing.ColorTranslator]::FromWin32($modifiedColorRef)
    }
    $changes.Dock = 'Fill'
    $changes.View = 'Details'
    $changes.FullRowSelect = $true
    $changes.CheckBoxes = $true
    $changes.ShowGroups = $true
    $changes.HideSelection = $false
    $changes.Tag = $Changelists
    [void]$changes.Columns.Add('主干改动路径', 475)
    [void]$changes.Columns.Add('扩展名', 80)
    [void]$changes.Columns.Add('状态', 90)
    [void]$changes.Columns.Add('属性状态', 90)
    [void]$changes.Columns.Add('LineChanges', '增删行', 108)
    for ($i = 0; $ColumnWidths -and $i -lt $changes.Columns.Count -and $i -lt $ColumnWidths.Count; $i++) {
        $width = 0
        if ([int]::TryParse([string]$ColumnWidths[$i], [ref]$width) -and $width -ge 0 -and $width -le 32767) {
            $changes.Columns[$i].Width = $width
        }
    }

    $namedGroups = New-Object 'System.Collections.Generic.Dictionary[string,System.Windows.Forms.ListViewGroup]' ([StringComparer]::Ordinal)
    $linkedItems = New-Object 'System.Collections.Generic.Dictionary[object,System.Collections.Generic.List[System.Windows.Forms.ListViewItem]]'
    $entries = @(foreach ($group in $Groups) {
        foreach ($entry in $group.Entries) { [pscustomobject]@{ Entry = $entry; CommitGroup = $group } }
    }) + @(foreach ($entry in $Unversioned) {
        [pscustomobject]@{ Entry = $entry; CommitGroup = $null }
    })
    $names = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    $groupCounts = New-Object 'System.Collections.Generic.Dictionary[string,int]' ([StringComparer]::Ordinal)
    $hasIgnoredGroup = $false
    foreach ($row in $entries) {
        $name = [string]$row.Entry.Changelist
        if (!$groupCounts.ContainsKey($name)) { $groupCounts.Add($name, 0) }
        if (!$row.Entry.IsDirectory) { $groupCounts[$name]++ }
        if ($name -ceq 'ignore-on-commit') { $hasIgnoredGroup = $true }
        elseif ($name) { [void]$names.Add($name) }
    }
    # TortoiseSVN puts unassigned entries first and the reserved group last.
    $groupNames = @('') + @($names)
    if ($hasIgnoredGroup) { $groupNames += 'ignore-on-commit' }
    foreach ($name in $groupNames) {
        if (!$groupCounts.ContainsKey($name)) { continue }
        $label = if ($name) { $name } else { '未分组' }
        $title = "$label ($($groupCounts[$name]) 个文件)"
        $listGroup = New-Object Windows.Forms.ListViewGroup("▾  $title")
        $listGroup.Name = $name
        $listGroup.Tag = $title
        $namedGroups.Add($name, $listGroup)
        [void]$changes.Groups.Add($listGroup)
    }
    $checkState = @{ Updating = $false }
    $changes.BeginUpdate()
    try {
        foreach ($row in ($entries | Sort-Object { $_.Entry.RelativePath })) {
            $entry = $row.Entry
            $listGroup = $namedGroups[[string]$entry.Changelist]
            $path = $entry.RelativePath
            if ($entry.Structural -and $entry.IsDirectory) { $path += '（含本次目录操作涉及的子路径）' }
            $item = New-Object Windows.Forms.ListViewItem($path, $listGroup)
            $extension = if ($entry.IsDirectory) { '' } else { [IO.Path]::GetExtension($entry.RelativePath) }
            [void]$item.SubItems.Add($extension)
            $statusLabel = if ($entry.State -eq 'unversioned') { '未添加' } else { $entry.State }
            [void]$item.SubItems.Add($statusLabel)
            [void]$item.SubItems.Add($entry.Properties)
            $lineChanges = if ($entry.IsDirectory -or $entry.State -eq 'unversioned') { '—' } else { '…' }
            [void]$item.SubItems.Add($lineChanges)
            $item.ForeColor = switch ($entry.State) {
                'added' { [Drawing.Color]::Purple }
                'deleted' { [Drawing.Color]::FromArgb(100, 0, 0) }
                'modified' { $modifiedColor }
                'replaced' { [Drawing.Color]::Purple }
                'unversioned' { [Drawing.SystemColors]::GrayText }
                default {
                    if ($entry.Properties -eq 'modified') { $modifiedColor } else { $changes.ForeColor }
                }
            }
            $item.Tag = $row
            if ($null -ne $row.CommitGroup) {
                if (!$linkedItems.ContainsKey($row.CommitGroup)) {
                    $linkedItems.Add($row.CommitGroup, (New-Object 'System.Collections.Generic.List[System.Windows.Forms.ListViewItem]'))
                }
                $linkedItems[$row.CommitGroup].Add($item)
            }
            [void]$changes.Items.Add($item)
        }
    } finally { $changes.EndUpdate() }

    # Changelists are visual groups. Dependencies must still be checked together,
    # including a move whose two endpoints appear under different headings.
    $onCheck = {
        param($sender, $eventArgs)
        if ($checkState.Updating) { return }
        $item = $sender.Items[$eventArgs.Index]
        $group = $item.Tag.CommitGroup
        if ($null -eq $group) {
            $eventArgs.NewValue = [Windows.Forms.CheckState]::Unchecked
            return
        }
        $checkState.Updating = $true
        try {
            foreach ($peer in $linkedItems[$group]) {
                if ($peer -ne $item) { $peer.Checked = $eventArgs.NewValue -eq [Windows.Forms.CheckState]::Checked }
            }
        } finally { $checkState.Updating = $false }
    }.GetNewClosure()
    $changes.Add_ItemCheck($onCheck)
    return $changes
}
