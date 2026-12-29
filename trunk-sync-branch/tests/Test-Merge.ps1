param([switch]$UiSmoke)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\core\Merge.Core.ps1"
$script:ProductionMerge = ${function:Invoke-ModuleMerge}
$script:ProductionHistoryWriter = ${function:Add-TortoiseMergeHistory}
$script:TestHistoryRoot = 'Software\SvnModuleMergeTests\' + [Guid]::NewGuid().ToString('N')
$script:HistoryCount = 0
$script:FailHistory = $false
function Add-TortoiseMergeHistory($Uuid, $Message) {
    if ($script:FailHistory) { throw 'Simulated history write failure' }
    $script:HistoryCount++
    $script:LastHistory = $Message
    & $script:ProductionHistoryWriter $Uuid $Message $script:TestHistoryRoot
}
# Existing scenarios explicitly exercise the full property mode.
function Invoke-ModuleMerge($Analysis, [string[]]$Selected, [bool]$DryRun, [bool]$ExcludeUnmatched, [bool]$AllowLocalChanges = $false, [string]$PropertyMergeMode = 'All', [bool]$ContinueOnConflict = $false, $Progress) {
    & $script:ProductionMerge $Analysis $Selected $DryRun $ExcludeUnmatched $AllowLocalChanges $PropertyMergeMode -ContinueOnConflict $ContinueOnConflict -Progress $Progress
}
$script:LogQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
$script:Assertions = 0
function Assert($Condition, [string]$Message) { if (!$Condition) { throw "FAIL: $Message" }; $script:Assertions++; Write-Host "PASS: $Message" }
function Assert-Throws([scriptblock]$Action, [string]$Message) { $thrown = $false; try { & $Action } catch { $thrown = $true }; Assert $thrown $Message }
function Run-SvnTest([string[]]$A) { Invoke-Svn -Arguments $A }
function Put([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }
function Commit([string]$Path) { [void](Run-SvnTest -A @('commit', '-m', 'test', $Path)); [void](Run-SvnTest -A @('update', $Path)); [xml]$x = Run-SvnTest -A @('info', '--xml', $repoUrl); return [long]$x.info.entry.revision }
function Analyze([long[]]$R, [string]$W = $branch, [string[]]$M = @('A','B')) { New-MergeAnalysis $W "$repoUrl/trunk" ($R -join ',') $M }
function Reset-Branch { [void](Run-SvnTest -A @('revert', '-R', $branch)); [void](Run-SvnTest -A @('update', $branch)) }

& {
    function Invoke-Svn([string[]]$Arguments) {
        if ($failLogRead) { throw 'Log unavailable' }
        return $logXml
    }
    $failLogRead = $false
    $source = @{ Source = 'https://example.invalid/trunk' }
    $body = "#123 【示例】修改说明`r`nhttps://example.invalid/task/123"
    $logXml = "<log><logentry revision='9'><msg>$body</msg></logentry></log>"
    Assert ((New-MergeHistoryMessage $source @(@{ Revisions = @(9) })) -ceq "$body`r`n(r9)") 'single revision preserves multiline original message'

    $logXml = "<log><logentry revision='12'><msg>$body</msg></logentry><logentry revision='10'><msg>第二条说明</msg></logentry><logentry revision='9'><msg>$body</msg></logentry><logentry revision='11'/></log>"
    $rows = @(@{ Revisions = @(12,10,9) }, @{ Revisions = @(9,11) })
    $suffix = '(r9,r10,r11,r12)'
    Assert ((New-MergeHistoryMessage $source $rows) -ceq "$body`r`n`r`n第二条说明`r`n$suffix") 'multiple revisions sort numerically, keep distinct messages and retain missing-message revisions'
    $logXml = '<log/>'
    Assert ((New-MergeHistoryMessage $source $rows) -ceq $suffix) 'empty log produces revision suffix only'
    $failLogRead = $true
    Assert ((New-MergeHistoryMessage $source $rows) -ceq $suffix) 'failed log query produces revision suffix only'
}

$testRoot = Join-Path (Split-Path -Parent $PSScriptRoot) ('.test-artifacts\svn-module-test-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
$repo = Join-Path $testRoot 'repo'
& svnadmin.exe create $repo
if ($LASTEXITCODE) { throw 'svnadmin create failed' }
$repoUrl = ([Uri]($repo.Replace('\','/') + '/')).AbsoluteUri.TrimEnd('/')
$trunk = Join-Path $testRoot '主干 空格'
$branch = Join-Path $testRoot '分支 空格'
Write-Host "Temporary repository retained for inspection: $testRoot"
[void](Run-SvnTest -A @('mkdir', "$repoUrl/trunk", "$repoUrl/branches", '-m', 'layout'))
[void](Run-SvnTest -A @('checkout', "$repoUrl/trunk", $trunk))
foreach ($name in @('A','B','Other')) {
    [void][IO.Directory]::CreateDirectory((Join-Path $trunk $name))
    Put (Join-Path $trunk "$name/file.txt") "base`n"
}
[void](Run-SvnTest -A @('add', "$trunk/A", "$trunk/B", "$trunk/Other")); [void](Commit $trunk)
[void](Run-SvnTest -A @('copy', "$repoUrl/trunk", "$repoUrl/branches/test", '-m', 'branch'))
[void](Run-SvnTest -A @('checkout', "$repoUrl/branches/test", $branch))
Assert ((@(Get-Revisions 'r1,3-5,3') -join ',') -eq '1,3,4,5') 'revision normalization and inclusive range'
Assert-Throws { Get-Revisions '5-3' } 'reject reverse range'
foreach ($modules in @(@('A','A/x'), @('A','a'), @('../A'), @('.'), @('A/../B'))) { Assert-Throws { Get-ModulePaths $modules } "reject invalid modules: $modules" }

Put "$trunk/A/file.txt" "trunk one`n"; $r1 = Commit $trunk
Put "$trunk/B/file.txt" "trunk two`n"; $r2 = Commit $trunk
[void](Run-SvnTest -A @('propset', 'test-property', 'yes', "$trunk/A")); $r3 = Commit $trunk
Put "$trunk/Other/file.txt" "outside`n"; $r4 = Commit $trunk
$a = Analyze @($r1,$r2,$r3,$r4)
$forwardContext = Get-WorkspaceContext $trunk $branch '主干 → 分支'
$reverseContext = Get-WorkspaceContext $trunk $branch '分支 → 主干'
Assert ($forwardContext.SourceUrl -eq "$repoUrl/trunk" -and $reverseContext.SourceUrl -eq "$repoUrl/branches/test" -and $reverseContext.WorkingCopy -eq $trunk) 'workspace contexts map both directions'
Assert-Throws { Get-WorkspaceContext $trunk $trunk '主干 → 分支' } 'same workspace URL rejected'
Assert-Throws { Get-WorkspaceInfo $testRoot } 'unversioned workspace rejected'
Assert ((Get-WorkspaceInfo $branch).Revision -ne '') 'workspace information exposes node revision'
Assert (@(Get-WorkspaceCommitPaths $trunk @('A','B')).Count -eq 2) 'standalone workspace commit validates module paths'
# A branch-only change can be analyzed and merged back through the new context.
Put "$branch/B/reverse.txt" "reverse change`n"
[void](Run-SvnTest -A @('add', "$branch/B/reverse.txt")); $reverseRevision = Commit $branch
[void](Run-SvnTest -A @('update', $trunk))
$reverseAnalysis = New-MergeAnalysis $reverseContext.WorkingCopy $reverseContext.SourceUrl "$reverseRevision" @('A','B') '分支 → 主干'
$reverseResult = Invoke-ModuleMerge $reverseAnalysis @('B') $true $false
Assert (!$reverseResult.Error -and !(Test-Path "$trunk/B/reverse.txt")) 'reverse workspace preview leaves target untouched'
Assert ($script:HistoryCount -eq 0) 'preview leaves history untouched'
$reverseResult = Invoke-ModuleMerge $reverseAnalysis @('B') $false $false
Assert (!$reverseResult.Error -and (Test-Path "$trunk/B/reverse.txt")) 'reverse workspace merge applies branch revision to trunk'
Assert ($script:HistoryCount -eq 1 -and $script:LastHistory -ceq "test`r`n(r$reverseRevision)") 'reverse merge records original message and revision'
[void](Commit $trunk)
[void](Run-SvnTest -A @('update', '-r', "$r1", "$branch/A/file.txt"))
$previewNoUpdate = & $script:ProductionMerge $a @('A') $true $true $false 'All' $true
Assert ($previewNoUpdate.Error -match 'E195020') 'preview does not update even when update-before-merge is enabled'
$script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
try {
    $autoUpdated = & $script:ProductionMerge $a @('A') $false $true $false 'All' $true
    $progress = $script:ProgressQueue.ToArray()
} finally { $script:ProgressQueue = $null }
Assert (!$autoUpdated.Error -and [IO.File]::ReadAllText("$branch/A/file.txt") -eq "trunk one`n") 'update-before-merge updates mixed revisions then applies merge'
Assert (($progress.Completed -join ',') -eq '0,1,2,3,4,5' -and ($progress.Total | Select-Object -Unique) -eq 5 -and
    $progress[1].Stage -eq '正在更新目标模块' -and $progress[2].Stage -eq '正在复核更新后的目标模块') 'update and revalidation each advance the batch by one step'
Reset-Branch
[void](Run-SvnTest -A @('update', '-r', "$r1", "$branch/A/file.txt"))
$mixed = Invoke-ModuleMerge $a @('A') $false $true
Assert ($mixed.Error -match 'E195020' -and $mixed.UpdateModule -eq 'A') 'mixed revision error identifies module for update prompt'
Assert ($mixed.HistoryMessage -ceq "test`r`n(r${r1},r${r3})" -and !$mixed.ChangedModules.Count) 'failed merge records selected revisions without reporting successful changes'
$resumeRequest = @{ Analysis = $mixed.Analysis; Selected = @('A'); DryRun = $true; AllowLocalChanges = $false; PropertyMergeMode = 'All' }
$script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
try {
    $resumed = Resume-ModuleMerge $resumeRequest 'A'
    $progress = $script:ProgressQueue.ToArray()
} finally { $script:ProgressQueue = $null }
Assert (!$resumed.Error -and $resumed.Analysis.Rows[0].Status -eq '预演完成') 'update then reanalyze resumes requested operation'
Assert (($progress.Completed -join ',') -eq '0,1,2,3,4,5' -and ($progress.Total | Select-Object -Unique) -eq 5 -and
    $progress[0].Stage -eq '正在更新模块' -and $progress[1].Stage -eq '正在重新分析尚未完成的模块') 'resumed work keeps one total across update, reanalysis and preview'
$afterUpdate = Invoke-ModuleMerge $a @('A') $true $true
Assert (!$afterUpdate.Error) 'module update fixes mixed revisions and permits a subsequent preview'
Assert ($a.Rows.Count -eq 2 -and $a.Unmatched.Count -eq 1) 'module grouping and unmatched paths'
Assert (($a.Rows[0].Revisions -join ',') -eq "$r1,$r3") 'per-module revisions include directory property change'
Assert-Throws { Invoke-ModuleMerge $a @('A') $true $false } 'unmatched paths require explicit exclusion'
$before = Run-SvnTest -A @('status','--xml', $branch)
$dry = Invoke-ModuleMerge $a @('A','B') $true $true
Assert (!$dry.Error) "dry-run succeeds: $($dry.Error)"
Assert ((Run-SvnTest -A @('status','--xml', $branch)) -eq $before -and [IO.File]::ReadAllText("$branch/A/file.txt") -eq "base`n") 'dry-run leaves content and status unchanged'
[void](Run-SvnTest -A @('propset', 'local-property', 'keep me', "$branch/A"))
$historyBefore = $script:HistoryCount
$withoutProps = & $script:ProductionMerge $a @('A','B') $false $true $true 'None'
Assert (!$withoutProps.Error) "unchecked Properties merge succeeds: $($withoutProps.Error)"
Assert ($script:HistoryCount -eq ($historyBefore + 1) -and $script:LastHistory -ceq "test`r`n(r${r1},r${r2},r${r3})") 'two modules with Properties off produce one history entry and deduplicate identical messages'
Assert ([IO.File]::ReadAllText("$branch/A/file.txt") -eq "trunk one`n") 'unchecked Properties keeps merged content'
$properties = Get-PropertySnapshot "$branch/A"
Assert ($properties[[IO.Path]::GetFullPath("$branch/A")].Count -eq 1 -and $properties[[IO.Path]::GetFullPath("$branch/A")].ContainsKey('local-property')) 'unchecked Properties preserves preexisting local property but removes incoming property and mergeinfo'
Reset-Branch
$script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
try {
    $result = Invoke-ModuleMerge $a @('A','B') $false $true
    $progress = $script:ProgressQueue.ToArray()
} finally { $script:ProgressQueue = $null }
Assert (($progress.Completed -join ',') -eq '0,1,2,3,4,5' -and ($progress.Total | Select-Object -Unique) -eq 5 -and
    $progress[2].Stage -eq '合并中' -and $progress[4].Stage -eq '正在汇总结果') 'two-module merge counts each check, merge and the final summary'
Assert (!$result.Error) "multi-module merge succeeds: $($result.Error)"
Assert ([IO.File]::ReadAllText("$branch/A/file.txt") -eq "trunk one`n" -and [IO.File]::ReadAllText("$branch/B/file.txt") -eq "trunk two`n") 'selected changes applied'
Assert ((Run-SvnTest -A @('propget', 'test-property', "$branch/A")).Trim() -eq 'yes') 'directory property merged'
Assert ((Run-SvnTest -A @('propget', 'svn:mergeinfo', "$branch/A")) -match '/trunk/A:') 'mergeinfo retained'
[void](Commit $branch); [void](Run-SvnTest -A @('update',$branch))
$historyBefore = $script:HistoryCount
$repeat = Invoke-ModuleMerge (Analyze @($r1,$r2,$r3)) @('A','B') $false $false
Assert (!$repeat.Error -and !@(Get-SvnStatus $branch).Count) 'repeat merge is a clean no-op'
Assert ($historyBefore -eq $script:HistoryCount) 'no-op does not record history'

Put "$branch/B/file.txt" "local edit`n"
$blocked = Invoke-ModuleMerge (Analyze @($r1,$r2)) @('A','B') $false $false
Assert ($blocked.Error -and $blocked.Analysis.Rows[0].Status -eq '未执行') 'all-target preflight rejects local edit before first merge'
Reset-Branch
[void](Run-SvnTest -A @('changelist', 'meta', "$branch/A/file.txt"))
$cleanList = Invoke-ModuleMerge (Analyze @($r1)) @('A') $true $false
Assert (!$cleanList.Error) 'clean changelist entry does not block merge'
[void](Run-SvnTest -A @('changelist', '--remove', "$branch/A/file.txt"))
$excluded = Invoke-ModuleMerge (Analyze @($r1,$r2)) @('A') $true $false
Assert ($excluded.Analysis.Rows[1].Status -eq '已排除') 'unselected module reported as excluded'

[void][IO.Directory]::CreateDirectory("$trunk/A/new dir")
Put "$trunk/A/new dir/中文@file.txt" "new`n"
[void](Run-SvnTest -A @('add', "$trunk/A/new dir")); $addRev = Commit $trunk
Put "$branch/A/file.txt" "local unrelated edit`n"
Put "$branch/A/untracked.txt" 'untracked content'
$allowedDry = Invoke-ModuleMerge (Analyze @($addRev)) @('A') $true $false $true
Assert (!$allowedDry.Error -and !(Test-Path "$branch/A/new dir")) 'allow-local dry-run succeeds without applying additions'
$added = Invoke-ModuleMerge (Analyze @($addRev)) @('A') $false $false $true
Assert (!$added.Error -and (Test-Path -LiteralPath "$branch/A/new dir/中文@file.txt")) 'internal addition and Unicode at-sign path'
Assert ([IO.File]::ReadAllText("$branch/A/file.txt") -eq "local unrelated edit`n" -and [IO.File]::ReadAllText("$branch/A/untracked.txt") -eq 'untracked content') 'merge preserves unrelated modified and unversioned files'
[void](Run-SvnTest -A @('revert', "$branch/A/file.txt"))
[void](Run-SvnTest -A @('propset', 'svn:ignore', 'untracked.txt', "$branch/A"))
[void](Commit $branch); [void](Run-SvnTest -A @('update',$branch))
[void](Run-SvnTest -A @('move', "$trunk/A/new dir/中文@file.txt@", "$trunk/A/new dir/moved.txt")); $moveRev = Commit $trunk
$moved = Invoke-ModuleMerge (Analyze @($moveRev)) @('A') $false $false
Assert (!$moved.Error -and (Test-Path "$branch/A/new dir/moved.txt") -and !(Test-Path -LiteralPath "$branch/A/new dir/中文@file.txt")) "internal move: $($moved.Error)"
[void](Commit $branch); [void](Run-SvnTest -A @('update',$branch))
[void](Run-SvnTest -A @('move', "$trunk/A/new dir/moved.txt", "$trunk/B/moved.txt")); $crossRev = Commit $trunk
$cross = Analyze @($crossRev)
Assert ($cross.Warnings.Count -eq 1 -and $cross.Rows.Count -eq 2) 'cross-module move identifies both modules'
$crossResult = Invoke-ModuleMerge $cross @('A','B') $false $false
Assert (!$crossResult.Error -and (Test-Path "$branch/B/moved.txt") -and !(Test-Path "$branch/A/new dir/moved.txt")) 'cross-module move applies both sides'
[void](Commit $branch); [void](Run-SvnTest -A @('update',$branch))
[void](Run-SvnTest -A @('delete', "$trunk/B/moved.txt")); $deleteRev = Commit $trunk
$deleted = Invoke-ModuleMerge (Analyze @($deleteRev)) @('B') $false $false
Assert (!$deleted.Error -and !(Test-Path "$branch/B/moved.txt")) 'internal deletion'
[void](Commit $branch); [void](Run-SvnTest -A @('update',$branch))

# Text conflict must stop before B; preflight is clean because divergence is committed.
Put "$branch/A/file.txt" "branch divergence`n"; [void](Commit $branch); [void](Run-SvnTest -A @('update',$branch))
Put "$trunk/A/file.txt" "trunk divergence`n"; Put "$trunk/B/file.txt" "must not merge`n"; $conflictRev = Commit $trunk
$historyBefore = $script:HistoryCount
$conflictDry = Invoke-ModuleMerge (Analyze @($conflictRev)) @('A','B') $true $false
Assert ($conflictDry.Error -and $conflictDry.Analysis.Rows[1].Status -eq '未执行' -and !@(Get-SvnStatus $branch).Count) 'dry-run conflict stops later module and leaves clean working copy'
Assert ($script:HistoryCount -eq $historyBefore) 'standalone preview failure leaves history untouched'
$script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
try {
    $conflict = Invoke-ModuleMerge (Analyze @($conflictRev)) @('A','B') $false $false
    $progress = $script:ProgressQueue.ToArray()
} finally { $script:ProgressQueue = $null }
Assert ($progress[-1].Module -ceq 'A' -and $progress[-1].Completed -eq 2 -and $progress[-1].Total -eq 5 -and
    !@($progress | Where-Object { $_.Stage -eq '合并中' -and $_.Module -eq 'B' }).Count) 'conflicted module does not advance progress or start later modules'
Assert ($conflict.Error -and $conflict.Analysis.Rows[1].Status -eq '未执行') 'text conflict stops later module'
Assert ($script:HistoryCount -eq ($historyBefore + 1) -and $script:LastHistory -ceq "test`r`n(r$conflictRev)" -and !$conflict.ChangedModules.Count) 'text conflict saves reusable history without reporting successful changes'
Assert (@(Get-SvnStatus "$branch/A" | Where-Object { $_.'wc-status'.GetAttribute('item') -eq 'conflicted' }).Count -gt 0) 'conflict preserved'
$existingConflict = Invoke-ModuleMerge (Analyze @($conflictRev)) @('A','B') $false $false $true
Assert ($existingConflict.Error -and $existingConflict.Analysis.Rows[0].Status -eq '未执行') 'allow-local still blocks existing conflicts before merge'
Reset-Branch
$partial = Invoke-ModuleMerge (Analyze @($r1,$conflictRev) $branch @('B','A')) @('A','B') $false $false
Assert ($partial.Error -and ($partial.ChangedModules -join ',') -eq 'B' -and $script:LastHistory -ceq "test`r`n(r${r1},r$conflictRev)") 'partial merge records all selected revisions and reports only completed changes'
Reset-Branch
$script:FailHistory = $true
$writeFailure = Invoke-ModuleMerge (Analyze @($conflictRev)) @('B') $false $false
Assert (!$writeFailure.Error -and [IO.File]::ReadAllText("$branch/B/file.txt") -eq "must not merge`n") 'history write failure preserves merge result'
Assert (@($script:LogQueue.ToArray() | Where-Object { $_ -like '*Simulated history write failure*' -and $_.EndsWith("test`r`n(r$conflictRev)") }).Count -eq 1) 'history failure logs copyable merge message'
$script:FailHistory = $false
Reset-Branch
# Revert leaves unversioned conflict artifacts on some SVN versions; use a fresh checkout for tree conflict.
$branch = Join-Path $testRoot 'tree branch'
[void](Run-SvnTest -A @('checkout', "$repoUrl/branches/test", $branch))
[void](Run-SvnTest -A @('delete', "$branch/A/file.txt")); [void](Commit $branch); [void](Run-SvnTest -A @('update',$branch))
$treePreview = & $script:ProductionMerge (Analyze @($conflictRev)) @('A','B') $true $false -ContinueOnConflict $true
Assert (!$treePreview.Error -and $treePreview.ConflictPaths.Count -eq 1 -and $treePreview.Analysis.Rows[1].Status -eq '预演完成') 'preview reports tree conflicts and checks later modules'
$tree = Invoke-ModuleMerge (Analyze @($conflictRev)) @('A','B') $false $false
Assert ($tree.Error -and $tree.Analysis.Rows[1].Status -eq '未执行') 'tree conflict stops later module'
Reset-Branch

foreach ($splitModules in @($false, $true)) {
    $files = @(1..9 | ForEach-Object {
        $module = if ($splitModules -and $_ -ge 7) { 'B' } else { 'A' }
        "$module/merge file $_.txt"
    })
    foreach ($file in $files) { Put "$trunk/$file" "merge base
" }
    [void](Run-SvnTest -A (@('add', '--force') + @($files | ForEach-Object { "$trunk/$_" })))
    [void](Commit $trunk)
    $continueUrl = "$repoUrl/branches/continue-$splitModules"
    $continueBranch = Join-Path $testRoot "continue $splitModules"
    [void](Run-SvnTest -A @('copy', "$repoUrl/trunk", $continueUrl, '-m', 'continue fixture'))
    [void](Run-SvnTest -A @('checkout', $continueUrl, $continueBranch))
    foreach ($file in $files) { Put "$trunk/$file" "incoming
" }
    $continueRev = Commit $trunk
    Put "$continueBranch/$($files[2])" "local divergence
"
    $modules = @(if ($splitModules) { 'A'; 'B' } else { 'A' })
    $analysis = Analyze @($continueRev) $continueBranch $modules
    $previewContinue = & $script:ProductionMerge $analysis $modules $true $false $true -ContinueOnConflict $true
    Assert (!$previewContinue.Error -and $previewContinue.ConflictPaths.Count -eq 1 -and
        $previewContinue.ConflictPaths[0] -like '*merge file 3.txt') "preview identifies the exact conflict (split modules: $splitModules)"
    Assert (@(Get-MergeConflictPaths @(Get-SvnStatus $continueBranch)).Count -eq 0 -and
        [IO.File]::ReadAllText("$continueBranch/$($files[-1])") -eq "merge base
") 'preview leaves the working copy unchanged'
    if ($splitModules) {
        Assert ($previewContinue.Analysis.Rows[1].Status -eq '预演完成') 'preview continues to the next module'
        Put "$continueBranch/$($files[-1])" 'second local divergence'
        $twoConflicts = & $script:ProductionMerge $analysis $modules $true $false $true -ContinueOnConflict $true
        Assert (!$twoConflicts.Error -and $twoConflicts.ConflictPaths.Count -eq 2 -and
            $twoConflicts.ConflictPaths[1] -like '*merge file 9.txt') 'preview collects conflict paths from both modules'
        [void](Run-SvnTest -A @('revert', "$continueBranch/$($files[-1])"))
    }
    $historyBefore = $script:HistoryCount
    $script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    try {
        $merged = & $script:ProductionMerge $analysis $modules $false $false $true -ContinueOnConflict $true
        $progress = $script:ProgressQueue.ToArray()
    } finally { $script:ProgressQueue = $null }
    Assert ($progress[-1].Total -eq (2 * $modules.Count + 1) -and $progress[-1].Completed -eq (2 * $modules.Count - 1)) "continued merge counts only successful modules (split modules: $splitModules)"
    Assert (!$merged.Error -and $merged.ConflictPaths.Count -eq 1 -and $merged.ConflictPaths[0] -like '*merge file 3.txt' -and
        $merged.Analysis.Rows[0].Status -eq '有冲突待处理') 'merge reports the preserved conflict and its path'
    Assert (@(Get-MergeConflictPaths @(Get-SvnStatus $continueBranch)).Count -eq 1) 'working copy has exactly one SVN conflict'
    $applied = @($files | Where-Object { [IO.File]::ReadAllText("$continueBranch/$_") -eq "incoming
" })
    Assert ($applied.Count -eq 8) "eight clean files out of nine are merged (split modules: $splitModules)"
    if ($splitModules) { Assert ($merged.Analysis.Rows[1].Status -eq '合并完成') 'merge completes the next module' }
    Assert ($script:HistoryCount -eq ($historyBefore + 1) -and $merged.HistoryMessage -ceq "test`r`n(r$continueRev)") 'continued merge saves the reusable log message once'
    [void](Run-SvnTest -A @('resolve', '--accept', 'theirs-full', "$continueBranch/$($files[2])"))
    Assert (@(Get-MergeConflictPaths @(Get-SvnStatus $continueBranch)).Count -eq 0 -and
        [IO.File]::ReadAllText("$continueBranch/$($files[2])") -eq "incoming
") 'recorded conflict can be resolved by the SVN client'
}

$updateTarget = Join-Path $testRoot 'continue update target'
$updateWriter = Join-Path $testRoot 'continue update writer'
[void](Run-SvnTest -A @('checkout', $continueUrl, $updateTarget))
[void](Run-SvnTest -A @('checkout', $continueUrl, $updateWriter))
Put "$updateWriter/$($files[2])" "committed branch edit
"
[void](Commit $updateWriter)
Put "$updateTarget/$($files[2])" "local update divergence
"
$updateBlocked = & $script:ProductionMerge (Analyze @($continueRev) $updateTarget) @('A','B') $false $false $true 'None' $true -ContinueOnConflict $true
Assert ($updateBlocked.Error -like '更新产生冲突*merge file 3.txt*' -and
    ($updateBlocked.Analysis.Rows.Status -join ',') -ceq '未执行,未执行' -and
    [IO.File]::ReadAllText("$updateTarget/$($files[-1])") -eq "merge base
") 'update conflict still stops all merges'

Put "$trunk/Other/file.txt" "later change
"
$otherRev = Commit $trunk
$failedBranch = Join-Path $testRoot 'continue command failure'
[void](Run-SvnTest -A @('checkout', $continueUrl, $failedBranch))
& {
    $runSvn = ${function:Invoke-Svn}
    function Invoke-Svn([string[]]$Arguments, [switch]$InvariantOutput) {
        if ($Arguments[0] -eq 'merge' -and $Arguments[-1] -eq (Join-Path $failedBranch 'B')) {
            $Arguments[-2] = "$repoUrl/missing@"
        }
        & $runSvn -Arguments $Arguments -InvariantOutput:$InvariantOutput
    }
    $failed = & $script:ProductionMerge (Analyze @($continueRev, $otherRev) $failedBranch @('A','B','Other')) @('A','B','Other') $false $false -ContinueOnConflict $true
    Assert ($failed.Error -like 'svn merge 失败*' -and ($failed.Analysis.Rows.Status -join ',') -ceq '有冲突待处理,失败/需检查,未执行') 'SVN command failure stops the batch and retains earlier conflict and pending statuses'
    Assert ($failed.ConflictPaths.Count -eq 1 -and [IO.File]::ReadAllText("$failedBranch/$($files[0])") -eq "incoming
" -and
        [IO.File]::ReadAllText("$failedBranch/Other/file.txt") -ne "later change
") 'command failure leaves earlier merge work and does not apply later changes'
}
[void](Run-SvnTest -A @('update',$trunk)); [void](Run-SvnTest -A @('delete', "$trunk/A")); $removeModuleRev = Commit $trunk
$struct = Analyze @($removeModuleRev)
Assert ($struct.Rows[0].Blocked.Length -gt 0) 'module deletion blocked during analysis'
$structChild = Analyze @($removeModuleRev) $branch @('A/new dir','B')
Assert ($structChild.Rows[0].Blocked.Length -gt 0) 'ancestor deletion blocks child module'
Assert-Throws { Test-MergeTargets $struct @('A') } 'blocked module cannot execute'

$mimeSource = "$trunk/B/mime assets"
[void][IO.Directory]::CreateDirectory($mimeSource)
foreach ($file in @('image.PNG', 'sound.wav', 'no-extension', 'move.asset')) {
    [IO.File]::WriteAllBytes("$mimeSource/$file", [byte[]]@(0, 1, 2))
}
Put "$mimeSource/content.txt" "original`n"
[void](Run-SvnTest -A @('add', '--no-auto-props', $mimeSource))
[void](Run-SvnTest -A @('propdel', 'svn:mime-type', "$mimeSource/sound.wav"))
[void](Run-SvnTest -A @('propset', 'svn:mime-type', 'application/octet-stream', "$mimeSource/image.PNG", "$mimeSource/no-extension", "$mimeSource/move.asset"))
[void](Run-SvnTest -A @('propset', 'svn:mime-type', 'text/plain', "$mimeSource/content.txt"))
[void](Run-SvnTest -A @('propset', 'test:original', 'keep', $mimeSource))
[void](Commit $trunk)

$mimeUrl = "$repoUrl/branches/mime"
$mimeBranch = Join-Path $testRoot 'MIME 分支'
[void](Run-SvnTest -A @('copy', "$repoUrl/trunk", $mimeUrl, '-m', 'mime branch baseline'))
[void](Run-SvnTest -A @('checkout', $mimeUrl, $mimeBranch))
$mimeTarget = "$mimeBranch/B/mime assets"
[void](Run-SvnTest -A @('propdel', 'svn:mime-type', "$mimeTarget/content.txt"))
[void](Commit $mimeBranch)
[void](Run-SvnTest -A @('propset', 'test:original', 'local', $mimeTarget))

[void](Run-SvnTest -A @('propset', 'svn:mime-type', 'image/png', "$mimeSource/image.PNG"))
[void](Run-SvnTest -A @('propset', 'svn:mime-type', 'audio/wav', "$mimeSource/sound.wav"))
[void](Run-SvnTest -A @('propdel', 'svn:mime-type', "$mimeSource/no-extension"))
Put "$mimeSource/content.txt" "new content`n"
[void](Run-SvnTest -A @('copy', "$mimeSource/image.PNG", "$mimeSource/copy.PNG"))
[void](Run-SvnTest -A @('move', "$mimeSource/move.asset", "$mimeSource/moved.asset"))
[IO.File]::WriteAllBytes("$mimeSource/new-file", [byte[]]@(0, 1, 2))
[void](Run-SvnTest -A @('add', "$mimeSource/new-file"))
[void](Run-SvnTest -A @('propset', 'svn:mime-type', 'application/x-fixture', "$mimeSource/new-file"))
[void](Run-SvnTest -A @('propset', 'test:incoming', 'drop', $mimeSource, "$mimeSource/copy.PNG", "$mimeSource/moved.asset", "$mimeSource/new-file"))
$mimeRevision = Commit $trunk

$mimeAnalysis = Analyze @($mimeRevision) $mimeBranch @('B')
$mimePropsBefore = Get-PropertySnapshot "$mimeBranch/B"
$mimeBefore = Get-MergeChangeSnapshot @(Get-SvnStatus "$mimeBranch/B") $mimePropsBefore
$previewMime = & $script:ProductionMerge $mimeAnalysis @('B') $true $false $true
Assert (!$previewMime.Error -and $mimeBefore -ceq (Get-MergeChangeSnapshot @(Get-SvnStatus "$mimeBranch/B") (Get-PropertySnapshot "$mimeBranch/B"))) 'MIME-only preview leaves the target untouched'
Assert (($script:LogQueue.ToArray() -join "`n") -like '*正式合并的属性模式为「仅 MIME 类型」*') 'preview logs the selected property mode'
$mimeResult = & $script:ProductionMerge $mimeAnalysis @('B') $false $false $true
Assert (!$mimeResult.Error -and $mimeResult.ChangedModules -ceq 'B') "default MIME-only merge applies the selected revision: $($mimeResult.Error)"
$mimeProps = Get-PropertySnapshot "$mimeBranch/B"
function Get-TestMime([string]$Name) {
    $props = $mimeProps[[IO.Path]::GetFullPath("$mimeTarget/$Name")]
    if ($props -and $props.ContainsKey('svn:mime-type')) {
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($props['svn:mime-type']))
    }
}
Assert ((Get-TestMime 'image.PNG') -ceq 'image/png' -and (Get-TestMime 'sound.wav') -ceq 'audio/wav' -and
    $null -eq (Get-TestMime 'no-extension')) 'MIME-only keeps property changes, additions and deletions across file types'
Assert ((Get-TestMime 'copy.PNG') -ceq 'image/png' -and (Get-TestMime 'moved.asset') -ceq 'application/octet-stream' -and
    (Get-TestMime 'new-file') -ceq 'application/x-fixture' -and !(Test-Path "$mimeTarget/move.asset")) 'MIME-only keeps properties on copied, moved and new files'
Assert (([IO.File]::ReadAllText("$mimeTarget/content.txt") -eq "new content`n") -and $null -eq (Get-TestMime 'content.txt')) 'content-only changes do not backfill an existing source MIME value'
$targetKey = [IO.Path]::GetFullPath($mimeTarget)
$moduleKey = [IO.Path]::GetFullPath("$mimeBranch/B")
Assert ($mimeProps[$targetKey].Count -eq 1 -and $mimeProps[$targetKey]['test:original'] -ceq $mimePropsBefore[$targetKey]['test:original'] -and
    $mimeProps[$moduleKey]['svn:mergeinfo'] -ceq $mimePropsBefore[$moduleKey]['svn:mergeinfo'] -and
    !@($mimeProps.Values | Where-Object { $_.ContainsKey('test:incoming') }).Count) 'other incoming properties are restored and preexisting local properties are preserved'

foreach ($mode in @('None', 'All')) {
    $otherModeBranch = Join-Path $testRoot "MIME $mode"
    [void](Run-SvnTest -A @('checkout', $mimeUrl, $otherModeBranch))
    $otherModeResult = & $script:ProductionMerge (Analyze @($mimeRevision) $otherModeBranch @('B')) @('B') $false $false $false $mode
    Assert (!$otherModeResult.Error) "$mode mode still merges the revision"
    $modePath = [IO.Path]::GetFullPath("$otherModeBranch/B/mime assets/new-file")
    $modeProps = (Get-PropertySnapshot "$otherModeBranch/B")[$modePath]
    if ($mode -eq 'None') {
        Assert (!$modeProps -and (Test-Path $modePath)) 'None mode removes MIME and other incoming properties from new files'
    } else {
        Assert ($modeProps.ContainsKey('svn:mime-type') -and $modeProps.ContainsKey('test:incoming')) 'All mode retains MIME and other incoming properties'
    }
}

$mimeConflictBranch = Join-Path $testRoot 'MIME 冲突'
[void](Run-SvnTest -A @('checkout', $mimeUrl, $mimeConflictBranch))
$mimeConflictFile = "$mimeConflictBranch/B/mime assets/image.PNG"
[void](Run-SvnTest -A @('propset', 'svn:mime-type', 'image/jpeg', $mimeConflictFile))
$mimeConflict = & $script:ProductionMerge (Analyze @($mimeRevision) $mimeConflictBranch @('B')) @('B') $false $false $true
Assert ($mimeConflict.Error -and $mimeConflict.ConflictPaths.Count -eq 1 -and $mimeConflict.ConflictPaths[0] -like '*image.PNG') 'MIME-only leaves the SVN property conflict for manual resolution'
$conflictEntry = @(Get-SvnStatus $mimeConflictFile)[0]
Assert ($conflictEntry.'wc-status'.GetAttribute('props') -eq 'conflicted' -and
    (Run-SvnTest -A @('propget', 'svn:mime-type', $mimeConflictFile)).Trim() -ceq 'image/jpeg') 'property resolution and the preexisting value remain intact'

$registry = [Microsoft.Win32.Registry]::CurrentUser
try {
    $settingsKey = $registry.OpenSubKey($script:TestHistoryRoot, $true)
    try { $settingsKey.SetValue('MaxHistoryItems', 2, [Microsoft.Win32.RegistryValueKind]::DWord) } finally { $settingsKey.Dispose() }
    foreach ($message in @('较早说明', '另一条说明', '较早说明')) {
        [void](& $script:ProductionHistoryWriter $a.Uuid $message $script:TestHistoryRoot)
    }
    $history = $registry.OpenSubKey("$script:TestHistoryRoot\History\commit$($a.Uuid)")
    try {
        Assert ($history.GetValue('logmsgs0') -ceq '较早说明' -and $history.GetValue('logmsgs1') -ceq '另一条说明' -and $null -eq $history.GetValue('logmsgs2') -and $history.GetValueKind('logmsgs0') -eq 'String') 'history moves duplicates to top, preserves Unicode and enforces configured limit'
    } finally { $history.Dispose() }
} finally { $registry.DeleteSubKeyTree($script:TestHistoryRoot, $false) }
Write-Host "SUCCESS: $script:Assertions assertions. Fixtures: $testRoot"

if ($UiSmoke) {
    $fixtureTrunk = $trunk; $fixtureBranch = $branch
    # Exercise the production event handlers and background runspace without touching user settings.
    Add-Type -AssemblyName System.Windows.Forms
    $testAppData = Join-Path $testRoot 'appdata'
    [void][IO.Directory]::CreateDirectory($testAppData)
    $previousAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = $testAppData
    $slowCorePath = Join-Path $testRoot 'SlowPreview.Core.ps1'
    $releaseSlowPreview = Join-Path $testRoot 'release-preview'
    $productionCore = (Resolve-Path -LiteralPath "$PSScriptRoot\..\src\core\Merge.Core.ps1").Path
    $slowCore = @'
. '{CORE}'
$nativeSvn = ${function:Invoke-Svn}
$releaseSlowPreview = Join-Path $PSScriptRoot 'release-preview'
function Invoke-Svn([string[]]$Arguments) {
    if ($Arguments[0] -eq 'merge') {
        $timeout = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.File]::Exists($releaseSlowPreview)) {
            if ($timeout.Elapsed.TotalSeconds -ge 8) { throw 'UI did not observe the paused preview command' }
            Start-Sleep -Milliseconds 30
        }
    }
    & $nativeSvn -Arguments $Arguments
}
'@
    [IO.File]::WriteAllText($slowCorePath, $slowCore.Replace('{CORE}', $productionCore.Replace("'", "''")), [Text.UTF8Encoding]::new($true))
    $script:UiState = @{ Phase = 0; Opened = $false; Analyzed = $false; Previewed = $false; Ticks = 0; WaitingTicks = 0 }
    $closer = New-Object Windows.Forms.Timer; $closer.Interval = 250
    $closer.Add_Tick({
        $script:UiState.Ticks++
        if ($script:UiState.Ticks -gt 120) { throw 'UI smoke timed out' }
        if ($script:UiState.Phase -eq 0) {
            $script:UiState.Opened = $form.Visible
            $trunk.Text = $fixtureTrunk; $branch.Text = $fixtureBranch; $revisions.Text = "$r2"
            $script:Modules = @('A','B')
            $script:UiState.Phase = 1
            $analyze.PerformClick()
        } elseif ($script:UiState.Phase -eq 1 -and !$script:Job) {
            $script:UiState.Analyzed = $grid.Rows.Count -eq 1 -and $preview.Enabled
            $script:UiState.Phase = 2
            $script:CorePath = $slowCorePath
            $preview.PerformClick()
            $script:UiState.ProgressStarted = $mergeProgressBar.Visible -and $mergeProgressBar.Style -eq 'Continuous' -and $mergePercentLabel.Text -eq '0%'
        } elseif ($script:UiState.Phase -eq 2 -and $script:Job) {
            if ($mergeProgressLabel.Text -like '预演中*' -and $mergeProgressBar.Value -eq 33 -and $mergePercentLabel.Text -eq '33%') {
                $script:UiState.WaitingTicks++
                if ($script:UiState.WaitingTicks -eq 2) { [IO.File]::WriteAllText($releaseSlowPreview, '') }
            }
        } elseif ($script:UiState.Phase -eq 2 -and !$script:Job) {
            $script:UiState.Previewed = $grid.Rows[0].Cells[4].Value -eq '预演完成'
            $script:UiState.ProgressFinished = $mergeProgressBar.Visible -and $mergeProgressBar.Value -eq 100 -and $mergePercentLabel.Text -eq '100%'
            $bitmap = New-Object Drawing.Bitmap($form.Width, $form.Height)
            $form.DrawToBitmap($bitmap, (New-Object Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
            $bitmap.Save((Join-Path $testRoot 'ui-smoke.png')); $bitmap.Dispose()
            $script:UiState.Phase = 3
            $form.Close()
        }
    })
    $closer.Start()
    try { . "$PSScriptRoot\..\src\ui\Merge.UI.ps1" } finally { $closer.Stop(); $closer.Dispose(); $env:LOCALAPPDATA = $previousAppData }
    Assert $script:UiState.Opened 'WinForms opens on STA thread'
    Assert $script:UiState.Analyzed 'UI analyze button completes background analysis'
    Assert $script:UiState.Previewed 'UI preview button completes background dry-run'
    Assert ($script:UiState.ProgressStarted -and $script:UiState.ProgressFinished) 'UI preview starts at zero and retains 100% on success'
    Assert ($script:UiState.WaitingTicks -ge 2) 'UI stays responsive and shows 33% while the single-module preview command is paused'
    $saved = Get-Content (Join-Path $testAppData 'SvnModuleMerge/settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert (($saved.Modules -join ',') -eq 'A,B' -and $saved.BranchWorkingCopy -eq $fixtureBranch -and $saved.TrunkWorkingCopy -eq $fixtureTrunk) 'UI settings persist'
}
