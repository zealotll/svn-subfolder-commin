$script:UiFont = [Drawing.Font]::new('Microsoft YaHei', 9)

function Update-OperationProgress($Job, $Label, $Bar, $PercentLabel) {
    $event = $null
    $latest = $null
    while ($Job.ProgressQueue.TryDequeue([ref]$event)) {
        $latest = $event
        if ($event.CommitProgress -and $event.Total -gt 0 -and $event.Completed -eq $event.Total) {
            $Job['CommitStatus'] = $event.Stage
        }
    }
    if (!$latest) { return }
    $Job.Progress = $latest
    $text = $latest.Stage
    $percent = if ($latest.Total -gt 0) { [int][Math]::Floor(100.0 * $latest.Completed / $latest.Total) } else { 0 }
    if ($latest.CommitProgress) {
        if ($latest.Total -gt 0 -and $latest.Completed -lt $latest.Total) {
            $text = "SVN 已报告 $($latest.Completed)/$($latest.Total - 1) 项 · $text"
        }
    } elseif ($latest.Total -gt 0) {
        $text += " · 已完成 $($latest.Completed)/$($latest.Total) 步"
    }
    $Bar.Style = 'Continuous'
    if ($percent -gt $Bar.Value) {
        # The themed Windows bar animates forward moves and paints decrements immediately.
        if ($percent -eq $Bar.Maximum) { $Bar.Maximum++ }
        $Bar.Value = $percent + 1
    }
    $Bar.Value = $percent
    $Bar.Maximum = 100
    $PercentLabel.Text = "$percent%"
    if ($latest.Module) { $text += " · 当前 $($latest.Module)" }
    if (!$latest.CommitProgress -and $Job['CommitStatus']) { $text = "$($Job['CommitStatus']) · $text" }
    $Label.Text = $text
}

function Show-UiMessage($Owner, [string]$Message, [string]$Title, [string]$Buttons = 'OK') {
    $popup = New-Object Windows.Forms.Form
    $popup.Font = $script:UiFont
    $popup.Text = $Title
    $popup.StartPosition = 'CenterParent'
    $popup.FormBorderStyle = 'FixedDialog'
    $popup.MaximizeBox = $false
    $popup.MinimizeBox = $false
    $popup.ShowInTaskbar = $false
    $popup.Padding = [Windows.Forms.Padding]::new(12)
    $flags = [Windows.Forms.TextFormatFlags]::WordBreak -bor [Windows.Forms.TextFormatFlags]::NoPrefix
    $textHeight = [Windows.Forms.TextRenderer]::MeasureText($Message, $script:UiFont, [Drawing.Size]::new(490, 0), $flags).Height
    $popup.ClientSize = [Drawing.Size]::new(540, [Math]::Min(420, [Math]::Max(125, $textHeight + 85)))

    $actions = New-Object Windows.Forms.FlowLayoutPanel
    $actions.Dock = 'Bottom'
    $actions.Height = 38
    $actions.FlowDirection = 'RightToLeft'
    $choices = switch ($Buttons) {
        'YesNo' { 'No'; 'Yes' }
        'OKCancel' { 'Cancel'; 'OK' }
        default { 'OK' }
    }
    $labels = @{ No = '否'; Yes = '是'; Cancel = '取消'; OK = '确定' }
    foreach ($choice in $choices) {
        $button = New-Object Windows.Forms.Button
        $button.Text = $labels[$choice]
        $button.DialogResult = $choice
        $button.Size = [Drawing.Size]::new(80, 28)
        $actions.Controls.Add($button)
        if ($choice -in @('OK', 'Yes')) { $popup.AcceptButton = $button }
        if ($choice -in @('No', 'Cancel') -or $Buttons -eq 'OK') { $popup.CancelButton = $button }
    }

    $body = New-Object Windows.Forms.TextBox
    $body.Dock = 'Fill'
    $body.Multiline = $true
    $body.ReadOnly = $true
    $body.BorderStyle = 'None'
    $body.BackColor = $popup.BackColor
    $body.ScrollBars = 'Vertical'
    $body.Text = $Message
    $popup.Controls.Add($body)
    $popup.Controls.Add($actions)
    $popup.ActiveControl = $popup.AcceptButton
    try { return $popup.ShowDialog($Owner) } finally { $popup.Dispose() }
}
