function Show-ModuleListManager {
    $state = @{ Lists = New-Object System.Collections.ArrayList; Index = -1; Dirty = $false; Saved = $false; Rendering = $false }
    foreach ($list in $script:Settings.ModuleLists) { [void]$state.Lists.Add([pscustomobject]@{ Id = $list.Id; Name = $list.Name; Paths = @($list.Paths) }) }
    $dialog = New-Object Windows.Forms.Form; $dialog.Text = '模块清单'; $dialog.Size = New-Object Drawing.Size(780,560); $dialog.MinimumSize = New-Object Drawing.Size(680,440); $dialog.StartPosition = 'CenterParent'
    $dialog.Font = $script:UiFont
    $layout = New-Object Windows.Forms.TableLayoutPanel; $layout.Dock = 'Fill'; $layout.ColumnCount = 1; $layout.RowCount = 3
    [void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',42)))
    [void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent',100)))
    [void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',42)))
    $dialog.Controls.Add($layout)
    $bar = New-Object Windows.Forms.FlowLayoutPanel; $bar.Dock = 'Fill'
    $picker = New-Object Windows.Forms.ComboBox; $picker.DropDownStyle = 'DropDownList'; $picker.Width = 220
    $bar.Controls.Add($picker)
    $new = New-Object Windows.Forms.Button; $new.Text = '新建'
    $copy = New-Object Windows.Forms.Button; $copy.Text = '复制'
    $rename = New-Object Windows.Forms.Button; $rename.Text = '重命名'
    $delete = New-Object Windows.Forms.Button; $delete.Text = '删除'
    foreach ($button in @($new,$copy,$rename,$delete)) { $bar.Controls.Add($button) }
    $layout.Controls.Add($bar,0,0)
    $text = New-Object Windows.Forms.TextBox; $text.Multiline = $true; $text.ScrollBars = 'Both'; $text.WordWrap = $false; $text.Dock = 'Fill'; $layout.Controls.Add($text,0,1)
    $actions = New-Object Windows.Forms.FlowLayoutPanel; $actions.Dock = 'Fill'; $actions.FlowDirection = 'RightToLeft'
    $save = New-Object Windows.Forms.Button; $save.Text = '保存'
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = '取消'; $cancel.DialogResult = 'Cancel'
    $actions.Controls.AddRange(@($save,$cancel)); $layout.Controls.Add($actions,0,2); $dialog.CancelButton = $cancel
    $capture = { if ($state.Index -ge 0) { $state.Lists[$state.Index].Paths = @($text.Lines | Where-Object { $_.Trim() }) } }
    $refresh = {
        param([string]$Id)
        $state.Rendering = $true
        $picker.Items.Clear()
        foreach ($list in $state.Lists) { [void]$picker.Items.Add($list.Name) }
        $index = 0
        for ($i=0; $i -lt $state.Lists.Count; $i++) { if ($state.Lists[$i].Id -ceq $Id) { $index = $i } }
        $state.Index = $index; $picker.SelectedIndex = $index; $text.Text = $state.Lists[$index].Paths -join "`r`n"
        $state.Rendering = $false
    }
    $askName = {
        param([string]$Initial)
        $prompt = New-Object Windows.Forms.Form; $prompt.Text = '清单名称'; $prompt.ClientSize = New-Object Drawing.Size(360,95); $prompt.StartPosition = 'CenterParent'; $prompt.FormBorderStyle = 'FixedDialog'; $prompt.MaximizeBox = $false; $prompt.MinimizeBox = $false
        $prompt.Font = $script:UiFont
        $input = New-Object Windows.Forms.TextBox; $input.Dock = 'Top'; $input.Text = $Initial
        $ok = New-Object Windows.Forms.Button; $ok.Text = '确定'; $ok.Dock = 'Bottom'; $ok.DialogResult = 'OK'
        $prompt.Controls.AddRange(@($input,$ok)); $prompt.AcceptButton = $ok
        try { if ($prompt.ShowDialog($dialog) -eq 'OK') { return $input.Text.Trim() } } finally { $prompt.Dispose() }
    }
    $picker.Add_SelectedIndexChanged({
        if ($state.Rendering -or $picker.SelectedIndex -lt 0) { return }
        & $capture
        $state.Index = $picker.SelectedIndex; $state.Rendering = $true
        $text.Text = $state.Lists[$state.Index].Paths -join "`r`n"; $state.Rendering = $false; $state.Dirty = $true
    })
    $text.Add_TextChanged({ if (!$state.Rendering) { $state.Dirty = $true } })
    $create = {
        param([bool]$Copy)
        & $capture
        $name = & $askName ''
        if ($null -eq $name) { return }
        if (!$name -or @($state.Lists | Where-Object { $_.Name -ieq $name }).Count) { Show-Error '清单名称不能为空或重复。'; return }
        $paths = @(); if ($Copy) { $paths = @($state.Lists[$state.Index].Paths) }
        $item = [pscustomobject]@{ Id = [Guid]::NewGuid().ToString('N'); Name = $name; Paths = $paths }
        [void]$state.Lists.Add($item); & $refresh $item.Id; $state.Dirty = $true
    }
    $new.Add_Click({ & $create $false }); $copy.Add_Click({ & $create $true })
    $rename.Add_Click({
        & $capture; $item = $state.Lists[$state.Index]; $name = & $askName $item.Name
        if ($null -eq $name) { return }
        if (!$name -or @($state.Lists | Where-Object { $_.Id -cne $item.Id -and $_.Name -ieq $name }).Count) { Show-Error '清单名称不能为空或重复。'; return }
        $item.Name = $name; & $refresh $item.Id; $state.Dirty = $true
    })
    $delete.Add_Click({
        if ($state.Lists.Count -le 1) { Show-Error '至少保留一份清单。'; return }
        if ((Show-UiMessage $dialog '删除当前清单？' '删除清单' 'YesNo') -ne 'Yes') { return }
        $state.Lists.RemoveAt($state.Index); & $refresh $state.Lists[0].Id; $state.Dirty = $true
    })
    $save.Add_Click({
        try {
            & $capture
            $lists = @(Test-ModuleLists @($state.Lists))
            $id = $state.Lists[$state.Index].Id
            # Persist a complete candidate first; failed writes never affect live settings.
            Save-Settings
            $candidate = $script:Settings.Clone(); $candidate.ModuleLists = $lists; $candidate.ActiveModuleListId = $id
            $candidate.Modules = @(($lists | Where-Object { $_.Id -ceq $id }).Paths)
            Write-SettingsFile $candidate
            $script:Settings = $candidate; Refresh-ModuleSelector
            Invalidate-Analysis; $state.Saved = $true; $dialog.Close()
        } catch { Show-Error $_.Exception.Message }
    })
    $dialog.Add_FormClosing({ param($sender,$eventArgs)
        if (!$state.Saved -and $state.Dirty -and (Show-UiMessage $dialog '放弃未保存的清单修改？' '未保存修改' 'YesNo') -ne 'Yes') { $eventArgs.Cancel = $true; $dialog.DialogResult = 'None' }
    })
    & $refresh $script:Settings.ActiveModuleListId
    try { [void]$dialog.ShowDialog($form) } finally { $dialog.Dispose() }
}
