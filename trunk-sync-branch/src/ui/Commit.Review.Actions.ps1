function Show-SyncCommitHistory($Owner, [string[]]$Entries = @()) {
    $picker = New-Object Windows.Forms.Form
    $picker.Text = 'Log History'
    $picker.Font = $script:UiFont
    $picker.StartPosition = 'CenterParent'
    $picker.ShowInTaskbar = $false
    $picker.ClientSize = [Drawing.Size]::new(640, 390)
    $picker.MinimumSize = [Drawing.Size]::new(440, 300)

    $layout = New-Object Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'
    $layout.Padding = [Windows.Forms.Padding]::new(10)
    $layout.ColumnCount = 1
    $layout.RowCount = 3
    foreach ($height in @(45, 55)) { [void]$layout.RowStyles.Add([Windows.Forms.RowStyle]::new('Percent', $height)) }
    [void]$layout.RowStyles.Add([Windows.Forms.RowStyle]::new('AutoSize'))
    $picker.Controls.Add($layout)

    $list = New-Object Windows.Forms.ListBox
    $list.Dock = 'Fill'
    $list.IntegralHeight = $false
    $list.AccessibleName = '历史提交说明'
    $layout.Controls.Add($list, 0, 0)
    foreach ($entry in $Entries) {
        $summary = ($entry -replace '\s+', ' ').Trim()
        if ($summary.Length -gt 180) { $summary = $summary.Substring(0, 180) + '…' }
        [void]$list.Items.Add($summary)
    }
    $preview = New-Object Windows.Forms.TextBox
    $preview.AccessibleName = '历史提交说明预览'
    $preview.Dock = 'Fill'
    $preview.Multiline = $true
    $preview.ReadOnly = $true
    $preview.ScrollBars = 'Vertical'
    $layout.Controls.Add($preview, 0, 1)
    $buttons = New-Object Windows.Forms.FlowLayoutPanel
    $buttons.Dock = 'Fill'
    $buttons.AutoSize = $true
    $buttons.FlowDirection = 'RightToLeft'
    $layout.Controls.Add($buttons, 0, 2)
    $cancelHistory = New-Object Windows.Forms.Button
    $cancelHistory.Text = '取消'
    $cancelHistory.DialogResult = 'Cancel'
    $useHistory = New-Object Windows.Forms.Button
    $useHistory.Text = '使用此说明'
    $useHistory.AutoSize = $true
    $useHistory.DialogResult = 'OK'
    $useHistory.Enabled = $false
    $buttons.Controls.AddRange(@($cancelHistory, $useHistory))
    $picker.AcceptButton = $useHistory
    $picker.CancelButton = $cancelHistory
    $list.Add_SelectedIndexChanged({
        $useHistory.Enabled = $list.SelectedIndex -ge 0
        $preview.Text = if ($useHistory.Enabled) { $Entries[$list.SelectedIndex] -replace '\r\n|\n|\r', "`r`n" } else { '' }
    })
    $list.Add_MouseDoubleClick({
        param($sender, $eventArgs)
        if ($sender.IndexFromPoint($eventArgs.Location) -ge 0) { $useHistory.PerformClick() }
    })
    if ($Entries.Count) {
        $list.SelectedIndex = 0
        $picker.ActiveControl = $list
    } else {
        $preview.Text = '当前仓库没有本地提交说明历史。'
        $picker.ActiveControl = $cancelHistory
    }
    try {
        if ($picker.ShowDialog($Owner) -eq 'OK' -and $list.SelectedIndex -ge 0) { return $Entries[$list.SelectedIndex] }
    } finally { $picker.Dispose() }
}

function Insert-SyncCommitHistory($Editor, [string]$History, [int]$Start, [int]$Length) {
    $History = $History -replace '\r\n|\n|\r', "`r`n"
    if (!$Editor.Text.StartsWith($History, [StringComparison]::Ordinal)) {
        $Editor.Select($Start, $Length)
        $Editor.SelectedText = if ($Editor.Text.Length) { $History + "`r`n" } else { $History }
    }
    [void]$Editor.Focus()
}

function Get-SyncCommitFileActions([object[]]$Entries) {
    $single = $Entries.Count -eq 1
    $versioned = $Entries.Count -gt 0
    $shell = $versioned
    $parent = if ($Entries.Count) { [IO.Path]::GetDirectoryName($Entries[0].Path) }
    foreach ($entry in $Entries) {
        if ($entry.State -eq 'unversioned') { $versioned = $false }
        if ([IO.Path]::GetDirectoryName($entry.Path) -ine $parent -or
            (![IO.File]::Exists($entry.Path) -and ![IO.Directory]::Exists($entry.Path))) { $shell = $false }
    }
    @{
        log = $single -and $Entries[0].HasRepositoryHistory
        # TortoiseSVN supplies an empty side for additions and deletions.
        diff = $single -and !$Entries[0].IsDirectory -and (
            $Entries[0].State -eq 'deleted' -or
            (($Entries[0].HasBase -or $Entries[0].State -eq 'added') -and [IO.File]::Exists($Entries[0].Path))
        )
        update = $versioned
        revert = $versioned
        explore = $single
        shell = $shell
    }
}

function Start-SyncCommitFileCommand([string]$Command, [string[]]$Paths) {
    $arguments = "/command:$Command /path:" + (ConvertTo-NativeArgument ($Paths -join '*'))
    if ($arguments.Length -gt 30000) { throw '所选路径过多，超过命令行长度限制。请减少选中项。' }
    Start-Process -FilePath (Get-TortoiseProcPath) -ArgumentList $arguments -PassThru -ErrorAction Stop
}

function Show-SyncCommitInExplorer([string]$Path) {
    $arguments = if ([IO.File]::Exists($Path) -or [IO.Directory]::Exists($Path)) {
        '/select,' + (ConvertTo-NativeArgument $Path)
    } else {
        $parent = [IO.Path]::GetDirectoryName($Path)
        while ($parent -and ![IO.Directory]::Exists($parent)) { $parent = [IO.Path]::GetDirectoryName($parent) }
        if (!$parent) { throw "找不到可打开的所在目录：$Path" }
        ConvertTo-NativeArgument $parent
    }
    Start-Process -FilePath explorer.exe -ArgumentList $arguments -ErrorAction Stop
}

function Initialize-SyncCommitNativeControls {
    if (!('SvnModuleMerge.ShellMenu' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'Commit.ShellMenu.cs') -ReferencedAssemblies System.Windows.Forms,System.Drawing -ErrorAction Stop
    }
}

function Get-SyncCommitClipboardText([object[]]$Rows, [string]$Kind, [int]$Column = -1) {
    $lines = foreach ($row in $Rows) {
        $entry = $row.Tag.Entry
        switch ($Kind) {
            'relative' { $entry.RelativePath }
            'absolute' { $entry.Path }
            'name' { [IO.Path]::GetFileName($entry.Path) }
            'all' { ($row.SubItems | ForEach-Object Text) -join "`t" }
            'column' { $row.SubItems[$Column].Text }
        }
    }
    $lines -join "`r`n"
}

function Read-SyncCommitChangelistName($Owner, [string[]]$Names, [string]$CurrentName) {
    $dialog = New-Object Windows.Forms.Form
    $dialog.Font = $script:UiFont
    $dialog.Text = if ($CurrentName) { '重命名分组（当前列表内）' } else { '新建 SVN 分组' }
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.ShowInTaskbar = $false
    $dialog.MinimizeBox = $false
    $dialog.MaximizeBox = $false
    $dialog.ClientSize = [Drawing.Size]::new(430, 116)
    $dialog.Padding = [Windows.Forms.Padding]::new(10)
    $label = New-Object Windows.Forms.Label
    $label.Text = '分组名称'
    $label.Dock = 'Top'
    $label.Height = 24
    $nameBox = New-Object Windows.Forms.TextBox
    $nameBox.Text = $CurrentName
    $nameBox.Dock = 'Top'
    $buttons = New-Object Windows.Forms.FlowLayoutPanel
    $buttons.Height = 35
    $buttons.Dock = 'Bottom'
    $buttons.FlowDirection = 'RightToLeft'
    $ok = New-Object Windows.Forms.Button
    $ok.Text = '确定'
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.DialogResult = 'Cancel'
    $buttons.Controls.AddRange(@($cancel, $ok))
    $dialog.Controls.AddRange(@($nameBox, $label, $buttons))
    $dialog.AcceptButton = $ok
    $dialog.CancelButton = $cancel
    $ok.Add_Click({
        $name = $nameBox.Text.Trim()
        if (!$name -or $name -match '[\x00-\x1f]') {
            [void](Show-UiMessage $dialog '请输入有效的分组名称。' $dialog.Text)
        } elseif ($name -cne $CurrentName -and $name -cin $Names) {
            [void](Show-UiMessage $dialog '这个名称已在当前列表中。请使用「移动到分组」或输入其他名称。' $dialog.Text)
        } else {
            $dialog.Tag = $name
            $dialog.DialogResult = 'OK'
        }
    })
    $dialog.ActiveControl = $nameBox
    $nameBox.SelectAll()
    try {
        if ($dialog.ShowDialog($Owner) -eq 'OK') { return [string]$dialog.Tag }
    } finally { $dialog.Dispose() }
}

function New-SyncCommitFileMenu([scriptblock]$Action, [scriptblock]$ChangeGroup) {
    $menu = New-Object Windows.Forms.ContextMenuStrip
    $menu.Font = $script:UiFont
    $menu.Tag = @{ Rows = @(); Column = -1; CopyColumn = $null; Move = $null; GroupClick = $null; Shell = $null }
    $run = {
        param($sender, $eventArgs)
        $entries = @($menu.Tag.Rows | ForEach-Object { $_.Tag.Entry })
        $command = [string]$sender.Tag
        try {
            if ((Get-SyncCommitFileActions $entries)[$command]) {
                $menu.Close()
                & $Action $command $entries
            }
        } catch { Show-Error $_.Exception.Message }
    }.GetNewClosure()
    foreach ($option in @(
        @{ Text = '显示日志 (&L)'; Command = 'log' }
        @{ Text = '与 BASE 比较 (&D)'; Command = 'diff' }
        @{ Text = '更新 (&U)'; Command = 'update' }
        @{ Text = '还原 (&R)'; Command = 'revert' }
        @{ Text = '在资源管理器中定位 (&E)'; Command = 'explore' }
    )) {
        $item = $menu.Items.Add($option.Text)
        $item.Tag = $option.Command
        $item.Add_Click($run)
    }
    $copy = $menu.Items.Add('复制到剪贴板 (&C)')
    $copyClick = {
        param($sender, $eventArgs)
        try {
            $value = Get-SyncCommitClipboardText $menu.Tag.Rows $sender.Tag $menu.Tag.Column
            if ($value.Length) { [Windows.Forms.Clipboard]::SetText($value) }
        } catch { Show-Error $_.Exception.Message }
    }.GetNewClosure()
    foreach ($option in @(
        @{ Text = '相对路径 (&R)'; Kind = 'relative' }
        @{ Text = '绝对路径 (&A)'; Kind = 'absolute' }
        @{ Text = '文件名 (&N)'; Kind = 'name' }
        @{ Text = '列表信息 (&I)'; Kind = 'all' }
        @{ Text = '右击列的值 (&V)'; Kind = 'column' }
    )) {
        $item = $copy.DropDownItems.Add($option.Text)
        $item.Tag = $option.Kind
        $item.Add_Click($copyClick)
        if ($option.Kind -eq 'column') { $menu.Tag.CopyColumn = $item }
    }
    $menu.Tag.Move = $menu.Items.Add('移动到分组 (&M)')
    $menu.Tag.GroupClick = {
        param($sender, $eventArgs)
        $entries = @($menu.Tag.Rows | ForEach-Object { $_.Tag.Entry })
        $menu.Close()
        & $ChangeGroup $entries $sender.Tag.Name $sender.Tag.Prompt
    }.GetNewClosure()
    $shell = $menu.Items.Add('Windows Shell (&S)')
    $shell.Tag = 'shell'
    $shell.Add_Click({ & $Action 'shell' @() }.GetNewClosure())
    $menu.Tag.Shell = $shell
    return $menu
}

function Update-SyncCommitMoveMenu($Menu, $List) {
    $move = $Menu.Tag.Move
    $items = $move.DropDownItems
    while ($items.Count) { $items[0].Dispose() }
    $entries = @($Menu.Tag.Rows | ForEach-Object { $_.Tag.Entry })
    $move.Enabled = $entries.Count -gt 0 -and !@($entries | Where-Object { $_.IsDirectory -or $_.State -eq 'unversioned' }).Count
    if (!$move.Enabled) { return }

    $create = $items.Add('新建分组… (&N)')
    $create.Tag = @{ Name = ''; Prompt = $true }
    $create.Add_Click($Menu.Tag.GroupClick)
    $remove = $items.Add('取消分组 (&R)')
    $remove.Tag = @{ Name = ''; Prompt = $false }
    $remove.Enabled = @($entries | Where-Object Changelist).Count -gt 0
    $remove.Add_Click($Menu.Tag.GroupClick)
    [void]$items.Add((New-Object Windows.Forms.ToolStripSeparator))
    $names = @($List.Tag | Where-Object { $_ -and $_ -cne 'ignore-on-commit' }) + 'ignore-on-commit'
    foreach ($name in $names) {
        $destination = $items.Add($name.Replace('&', '&&'))
        $destination.Tag = @{ Name = $name; Prompt = $false }
        $destination.Enabled = @($entries | Where-Object { $_.Changelist -cne $name }).Count -gt 0
        $destination.Add_Click($Menu.Tag.GroupClick)
    }
}

function New-SyncCommitGroupMenu([scriptblock]$ChangeGroup) {
    $menu = New-Object Windows.Forms.ContextMenuStrip
    $menu.Font = $script:UiFont
    $menu.Tag = @{ List = $null; Group = $null; Rename = $null; Remove = $null; Rows = @(); Move = $null; GroupClick = $null }
    $expand = $menu.Items.Add('展开全部分组')
    $collapse = $menu.Items.Add('折叠全部分组')
    $collapse.Tag = $true
    $setGroups = {
        param($sender, $eventArgs)
        $list = $menu.Tag.List
        $list.BeginUpdate()
        try { foreach ($group in $list.Groups) { $list.SetGroupCollapsed($group, [bool]$sender.Tag) } }
        finally { $list.EndUpdate() }
    }.GetNewClosure()
    $expand.Add_Click($setGroups)
    $collapse.Add_Click($setGroups)
    [void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
    $rename = $menu.Items.Add('重命名分组（当前列表内）…')
    $remove = $menu.Items.Add('取消本组文件的分组')
    $rename.Tag = $true
    $edit = {
        param($sender, $eventArgs)
        $group = $menu.Tag.Group
        $entries = @($group.Items | ForEach-Object { $_.Tag.Entry })
        $name = if ($sender.Tag) { $group.Name } else { '' }
        $menu.Close()
        & $ChangeGroup $entries $name ([bool]$sender.Tag)
    }.GetNewClosure()
    $rename.Add_Click($edit)
    $remove.Add_Click($edit)
    $menu.Tag.Rename = $rename
    $menu.Tag.Remove = $remove
    $menu.Tag.Move = $menu.Items.Add('移动本组已纳管文件到分组')
    $menu.Tag.GroupClick = {
        param($sender, $eventArgs)
        $entries = @($menu.Tag.Rows | ForEach-Object { $_.Tag.Entry })
        $menu.Close()
        & $ChangeGroup $entries $sender.Tag.Name $sender.Tag.Prompt
    }.GetNewClosure()
    return $menu
}

function Connect-SyncCommitFileMenu($List, $Menu, [scriptblock]$Compare, $GroupMenu) {
    $List.Add_MouseUp({
        param($sender, $eventArgs)
        if ($eventArgs.Button -ne 'Right') { return }
        $group = $sender.FindGroupHeader($eventArgs.Location)
        if ($group) {
            $GroupMenu.Tag.List = $sender
            $GroupMenu.Tag.Group = $group
            $GroupMenu.Tag.Rename.Enabled = [bool]$group.Name -and $group.Name -cne 'ignore-on-commit'
            $GroupMenu.Tag.Remove.Enabled = [bool]$group.Name
            $GroupMenu.Tag.Rows = @($group.Items | Where-Object { !$_.Tag.Entry.IsDirectory -and $_.Tag.Entry.State -ne 'unversioned' })
            Update-SyncCommitMoveMenu $GroupMenu $sender
            $GroupMenu.Show($sender, $eventArgs.Location)
            return
        }
        $hit = $sender.HitTest($eventArgs.Location)
        if (!$hit.Item) { return }
        if (!$hit.Item.Selected) {
            $sender.SelectedItems.Clear()
            $hit.Item.Selected = $true
        }
        $sender.FocusedItem = $hit.Item
        $Menu.Tag.Rows = @($sender.SelectedItems | ForEach-Object { $_ })
        $Menu.Tag.Column = $hit.Item.SubItems.IndexOf($hit.SubItem)
        $entries = @($Menu.Tag.Rows | ForEach-Object { $_.Tag.Entry })
        $available = Get-SyncCommitFileActions $entries
        foreach ($option in $Menu.Items) {
            if ($option.Tag) { $option.Enabled = $available[$option.Tag] }
        }
        $Menu.Tag.CopyColumn.Enabled = $Menu.Tag.Column -ge 0
        Update-SyncCommitMoveMenu $Menu $sender
        try {
            $paths = if ($available.shell) { @($entries | ForEach-Object Path) } else { @() }
            [SvnModuleMerge.ShellMenu]::ShowFileMenu($sender.FindForm().Handle, $sender.PointToScreen($eventArgs.Location),
                $Menu.Items, $Menu.Tag.Shell, [string[]]@($paths))
        } catch { Show-Error $_.Exception.Message }
    }.GetNewClosure())
    $List.Add_PreviewKeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyData -eq [Windows.Forms.Keys]::Enter) {
            $eventArgs.IsInputKey = $true
        }
    })
    $List.Add_KeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.KeyData -ne [Windows.Forms.Keys]::Enter) { return }
        $eventArgs.SuppressKeyPress = $true
        if ($sender.SelectedItems.Count -eq 0) { return }
        $item = $sender.FocusedItem
        if (!$item -or !$item.Selected) { $item = $sender.SelectedItems[0] }
        & $Compare $item.Tag.Entry
    }.GetNewClosure())
    $List.Add_MouseDoubleClick({
        param($sender, $eventArgs)
        if ($eventArgs.Button -ne 'Left') { return }
        $hit = $sender.HitTest($eventArgs.Location)
        if (!$hit.Item -or ($hit.Location -band [Windows.Forms.ListViewHitTestLocations]::StateImage)) { return }
        & $Compare $hit.Item.Tag.Entry
    }.GetNewClosure())
}
