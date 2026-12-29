function Convert-WorkspaceSettings($Old) {
    $result = @{ SchemaVersion = 4; TrunkWorkingCopy = ''; BranchWorkingCopy = ''; Modules = @('Main/Assets/Scripts', 'Main/Assets/Art/UI'); Directions = @{} }
    foreach ($key in @('主干 → 分支', '分支 → 主干')) {
        $entry = $null
        if ($Old -and $Old.PSObject.Properties['Directions'] -and $Old.Directions.PSObject.Properties[$key]) { $entry = $Old.Directions.PSObject.Properties[$key].Value }
        elseif ($key -eq '主干 → 分支' -and $Old -and !$Old.PSObject.Properties['Directions']) { $entry = $Old }
        $options = @{ Revisions = ''; AllowLocalChanges = $false; PropertyMergeMode = 'MimeOnly'; UpdateBeforeMerge = $false; ContinueOnConflict = $false }
        foreach ($name in @($options.Keys)) { if ($entry -and $entry.PSObject.Properties[$name]) { $options[$name] = $entry.$name } }
        if ($options.PropertyMergeMode -cnotin @('MimeOnly', 'None', 'All')) { $options.PropertyMergeMode = 'MimeOnly' }
        if ($entry -and !$entry.PSObject.Properties['PropertyMergeMode'] -and
            $entry.PSObject.Properties['MergeProperties'] -and $entry.MergeProperties -eq $true) {
            $options.PropertyMergeMode = 'All'
        }
        $result.Directions[$key] = $options
        if ($entry -and $entry.PSObject.Properties['WorkingCopy']) {
            if ($key -eq '主干 → 分支') { $result.BranchWorkingCopy = [string]$entry.WorkingCopy } else { $result.TrunkWorkingCopy = [string]$entry.WorkingCopy }
        }
    }
    $result.SyncCommitColumnWidths = @()
    foreach ($name in @('TrunkWorkingCopy','BranchWorkingCopy','Modules','SyncCommitColumnWidths')) { if ($Old -and $Old.PSObject.Properties[$name]) { $result[$name] = $Old.$name } }
    $result.SyncCommitWindowState = 'Normal'
    if ($Old -and $Old.PSObject.Properties['SyncCommitWindowState'] -and
        $Old.SyncCommitWindowState -cin @('Normal', 'Maximized', 'Minimized')) {
        $result.SyncCommitWindowState = $Old.SyncCommitWindowState
    }
    $result.ModuleLists = @([pscustomobject]@{ Id = 'default'; Name = '默认清单'; Paths = @($result.Modules) })
    $result.ActiveModuleListId = 'default'
    if ($Old -and $Old.PSObject.Properties['ModuleLists']) {
        $result.ModuleLists = @(Test-ModuleLists @($Old.ModuleLists))
        if ($Old.PSObject.Properties['ActiveModuleListId']) { $result.ActiveModuleListId = [string]$Old.ActiveModuleListId }
        if (!@($result.ModuleLists | Where-Object { $_.Id -ceq $result.ActiveModuleListId }).Count) { $result.ActiveModuleListId = $result.ModuleLists[0].Id }
    }
    $result.Modules = @(($result.ModuleLists | Where-Object { $_.Id -ceq $result.ActiveModuleListId }).Paths)
    return $result
}

function Test-ModuleLists([object[]]$Lists) {
    if (!$Lists.Count) { throw '至少保留一份清单。' }
    $names = @{}; $ids = @{}
    foreach ($list in $Lists) {
        $name = ([string]$list.Name).Trim(); $id = [string]$list.Id
        if (!$name -or $names.ContainsKey($name)) { throw "清单名称不能为空或重复：$name" }
        if (!$id -or $ids.ContainsKey($id)) { throw '清单 ID 为空或重复。' }
        $names[$name] = $true; $ids[$id] = $true
        [pscustomobject]@{ Id = $id; Name = $name; Paths = @(Get-ModulePaths @($list.Paths)) }
    }
}
