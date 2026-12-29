$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\core\Merge.Core.ps1"
. "$PSScriptRoot\..\src\core\Workspace.Settings.ps1"
$legacy = Convert-WorkspaceSettings ([pscustomobject]@{ Modules = @('code','audio') })
if (($legacy.ModuleLists[0].Paths -join ',') -ne 'code,audio') { throw 'Legacy paths lost' }
$lists = @([pscustomobject]@{Id='code';Name=' Code ';Paths=@('code')},[pscustomobject]@{Id='audio';Name='Audio';Paths=@('code','audio')})
$valid = @(Test-ModuleLists $lists)
if ($valid[0].Name -ne 'Code') { throw 'Name trimming failed' }
foreach ($bad in @(
    @(),
    @([pscustomobject]@{Id='x';Name='';Paths=@('code')}),
    @($valid[0],[pscustomobject]@{Id='z';Name='code';Paths=@('code')}),
    @([pscustomobject]@{Id='x';Name='X';Paths=@('code','code/sub')})
)) {
    $failed=$false; try { Test-ModuleLists $bad } catch { $failed=$true }
    if (!$failed) { throw 'Invalid lists accepted' }
}
$timer=$null;$form=$null
$previous=$env:LOCALAPPDATA
$env:LOCALAPPDATA=Join-Path (Split-Path -Parent $PSScriptRoot) ('.test-artifacts\lists-'+[Guid]::NewGuid().ToString('N'))
try {
    $script:UiRoot=(Resolve-Path -LiteralPath "$PSScriptRoot\..\src\ui").Path
    $ui=[IO.File]::ReadAllText((Join-Path $script:UiRoot 'Merge.UI.ps1')).Replace('$PSScriptRoot','${script:UiRoot}')
    Invoke-Expression $ui.Substring(0,$ui.IndexOf('$timer.Start()'))
    $script:Settings.ModuleLists=$valid; $script:Settings.ActiveModuleListId='code';Refresh-ModuleSelector;Save-Settings
    $revisions.Text='42';$script:Analysis='old'
    $moduleSelector.SelectedIndex=1
    if (($script:Modules -join ',') -ne 'code,audio' -or $null -ne $script:Analysis -or $revisions.Text -ne '42') { throw 'Switch did not apply cleanly' }
    $direction.SelectedIndex=1
    if ($moduleSelector.Text -ne 'Audio') { throw 'Direction changed list' }
    Set-Busy $true
    if ($moduleSelector.Enabled -or $editModules.Enabled) { throw 'Busy list editing allowed' }
    Set-Busy $false
    $disk=Convert-WorkspaceSettings (Get-Content $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json)
    if ($disk.ActiveModuleListId -ne 'audio' -or $disk.ModuleLists.Count -ne 2) { throw 'List persistence failed' }
    # Exercise the real manager with a timer in its modal event loop.
    $script:ManagerCheck=@{Done=$false; Failure=$null}
    $watch=New-Object Windows.Forms.Timer;$watch.Interval=200
    $watch.Add_Tick({
        if ($script:ManagerCheck.Done) { return }
        $script:ManagerCheck.Done=$true
        try {
            $text.Text='draft only'
            $state.Dirty=$false # Permit cancellation without a confirmation dialog.
            $cancel.PerformClick()
        } catch { $script:ManagerCheck.Failure=$_; $dialog.Close() }
    })
    $watch.Start();try { Show-ModuleListManager } finally {$watch.Stop();$watch.Dispose()}
    if ($script:ManagerCheck.Failure) {throw $script:ManagerCheck.Failure}
    if (($script:Modules -join ',') -ne 'code,audio') {throw 'Manager cancellation modified active list'}
    $script:Writer=${function:Write-SettingsFile}
    $script:ManagerCheck=@{Phase=0;Failure=$null;ErrorSeen=$false}
    function Show-Error([string]$Message) {$script:ManagerCheck.ErrorSeen=$true}
    $watch=New-Object Windows.Forms.Timer;$watch.Interval=200
    $watch.Add_Tick({
        try {
            if ($script:ManagerCheck.Phase -eq 0) {
                $script:ManagerCheck.Phase=1
                $text.Text="code`r`naudio`r`nextra"
                Set-Item function:script:Write-SettingsFile {param($data) throw 'simulated disk failure'}
                $save.PerformClick()
                if (!$dialog.Visible -or !$script:ManagerCheck.ErrorSeen -or ($script:Modules -join ',') -ne 'code,audio') {throw 'Failed save affected live state or lost draft'}
                Set-Item function:script:Write-SettingsFile $script:Writer
            } else {
                $save.PerformClick()
            }
        } catch {$script:ManagerCheck.Failure=$_;$state.Saved=$true;$dialog.Close()}
    })
    $watch.Start();try {Show-ModuleListManager} finally {$watch.Stop();$watch.Dispose();Set-Item function:script:Write-SettingsFile $script:Writer}
    if ($script:ManagerCheck.Failure) {throw $script:ManagerCheck.Failure}
    if (($script:Modules -join ',') -ne 'code,audio,extra') {throw 'Saved draft was not applied'}
    Write-Host 'PASS: manager failed save retains draft and live state; subsequent save applies draft'
    Write-Host 'PASS: migration, validation, list switch, persistence, direction independence, busy controls, manager cancel isolation'
} finally {if($timer){$timer.Dispose()};if($form){$form.Dispose()};$env:LOCALAPPDATA=$previous}
