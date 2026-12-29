$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$uiRoot = (Resolve-Path -LiteralPath "$PSScriptRoot\..\src\ui").Path
. "$uiRoot\Ui.Appearance.ps1"
# Exercise the actual picker construction without SVN access or the main window.
$sourceText = [IO.File]::ReadAllText((Join-Path $uiRoot 'Merge.UI.ps1'))
$start = $sourceText.IndexOf('        $dialog = New-Object Windows.Forms.Form', $sourceText.IndexOf('$chooseVersions.Add_Click'))
$end = $sourceText.IndexOf('        $render = {', $start)
Invoke-Expression $sourceText.Substring($start, $end - $start)
try {
    $dialog.ShowInTaskbar = $false
    $dialog.StartPosition = 'Manual'
    $dialog.Location = New-Object Drawing.Point(-20000, -20000)
    $dialog.Show()
    [void]$list.Rows.Add($false, 914794, 'tester', '2026-09-17 21:18', 'First revision must be fully visible')
    [void]$dialog.Handle
    [void]$list.Handle
    foreach ($size in @(@(980,620), @(800,400), @(1400,900))) {
        $dialog.Size = New-Object Drawing.Size($size[0], $size[1])
        $dialog.PerformLayout(); $pickerLayout.PerformLayout(); $list.PerformLayout()
        if ($list.Top -lt $top.Bottom -or $list.Bottom -gt $bottom.Top) { throw 'Picker regions overlap' }
        $cell = $list.GetCellDisplayRectangle(1, 0, $false)
        if ($cell.Top -lt $list.ColumnHeadersHeight -or $cell.Bottom -gt $list.ClientSize.Height) { throw 'First row is clipped' }
        $list.Columns[3].Width = 180
        if ($list.Columns[3].Width -ne 180) { throw 'Column resizing failed' }
        Write-Host "PASS: $($size -join 'x') header and first row fully within separate layout region; column resizable"
    }
} finally { $dialog.Dispose() }
