$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\core\Merge.Core.ps1"
. "$PSScriptRoot\..\src\ui\Commit.Review.Actions.ps1"

$addSharedHistory = ${function:Add-TortoiseMergeHistory}
$script:History = New-Object 'System.Collections.Generic.List[string]'
function Add-TortoiseMergeHistory($Uuid, $Message) {
    $script:History.Add($Message)
    return $true
}
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected [$Expected], got [$Actual]" }
    Write-Host "PASS: $Label"
}
function Assert-Rejected([scriptblock]$Action, [string]$Pattern, [string]$Label) {
    $errorText = ''
    try { [void](& $Action) } catch { $errorText = $_.Exception.Message }
    if ($errorText -notmatch $Pattern) { throw "$Label unexpected result [$errorText]" }
    Write-Host "PASS: $Label"
}
function Run-SyncTestSvn([string[]]$ArgsList) { Invoke-Svn $ArgsList }
function Get-TestHead { (Run-SyncTestSvn -ArgsList @('info', '--show-item', 'revision', $repoUrl)).Trim() }
function Set-TestSelection($Request, [string[]]$Paths, [string]$Message) {
    $review = New-SyncCommitReview $Request
    $Request.Context = $review.Context
    $Request.SelectedGroups = @($review.Groups | Where-Object {
        @($_.Entries | Where-Object { $_.RelativePath -in $Paths }).Count
    })
    $Request.Message = $Message
    return $review
}

$root = Join-Path (Split-Path -Parent $PSScriptRoot) ('.test-artifacts\commit-sync-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$repo = Join-Path $root 'repository'
& svnadmin.exe create $repo
if ($LASTEXITCODE) { throw 'svnadmin create failed' }
$repoUrl = ([Uri]($repo + '\')).AbsoluteUri.TrimEnd('/')
$trunk = Join-Path $root '主干 空格'
$branch = Join-Path $root '分支 空格'
$request = @{ Trunk = $trunk; Branch = $branch; Modules = @('A', 'B'); UpdateBeforeMerge = $true; AllowLocalChanges = $false; PropertyMergeMode = 'MimeOnly' }
[void](Run-SyncTestSvn -ArgsList @('mkdir', "$repoUrl/trunk", "$repoUrl/branches", '-m', 'layout'))
[void](Run-SyncTestSvn -ArgsList @('checkout', "$repoUrl/trunk", $trunk))
foreach ($module in $request.Modules) {
    [void][IO.Directory]::CreateDirectory((Join-Path $trunk $module))
    [IO.File]::WriteAllText("$trunk/$module/file.txt", "base`n")
}
[IO.File]::WriteAllText("$trunk/A/clean.txt", 'unchanged')
[void](Run-SyncTestSvn -ArgsList @('add', "$trunk/A", "$trunk/B"))
[void](Run-SyncTestSvn -ArgsList @('commit', '-m', 'base', $trunk))
[void](Run-SyncTestSvn -ArgsList @('copy', "$repoUrl/trunk", "$repoUrl/branches/release", '-m', 'branch'))
[void](Run-SyncTestSvn -ArgsList @('checkout', "$repoUrl/branches/release", $branch))
Write-Host "Test working copies: $root"

$message = "主干提交说明`r`n第二行"
[IO.File]::WriteAllText("$trunk/A/file.txt", "sync change`n")
[void](Run-SyncTestSvn -ArgsList @('propset', 'svn:mime-type', 'text/plain', "$trunk/A/file.txt"))
[void](Run-SyncTestSvn -ArgsList @('propset', 'test:ignored-in-sync', 'drop', "$trunk/A/file.txt"))
[IO.File]::WriteAllText("$trunk/B/file.txt", "leave uncommitted`n")
[IO.File]::WriteAllText("$trunk/A/unversioned.txt", "leave unversioned`n")
[void](New-Item -ItemType Junction -Path "$trunk/A/local-junction" -Target "$trunk/B")
[void][IO.Directory]::CreateDirectory("$trunk/A/new-directory")
[void](Run-SyncTestSvn -ArgsList @('changelist', 'font', "$trunk/A/file.txt"))
[void](Run-SyncTestSvn -ArgsList @('changelist', '暂存', "$trunk/A/clean.txt"))
$head = Get-TestHead
$review = Set-TestSelection $request @('A\file.txt') $message
Assert-Equal $review.Groups.Count 2 'review lists only versioned work'
Assert-Equal (($review.Unversioned.RelativePath | Sort-Object) -join ',') 'A\new-directory,A\unversioned.txt' 'unversioned files and regular directories are listed, junctions are hidden'
Assert-Equal $request.SelectedGroups[0].Entries[0].Changelist 'font' 'review retains SVN changelist name'
Assert-Equal ($review.Changelists -ccontains '暂存') $true 'clean changelist remains available as a destination'
Assert-Equal $request.SelectedGroups[0].Entries[0].HasBase $true 'modified file can be compared to BASE'
Assert-Equal $review.Unversioned[0].HasRepositoryHistory $false 'unversioned entries have no repository log'
Assert-Equal $review.Context.Uuid (Get-WorkspaceInfo $trunk).Uuid 'history uses the trunk repository UUID'
$testHistoryRoot = 'Software\SvnModuleMergeTest-' + [Guid]::NewGuid().ToString('N')
try {
    [void](& $addSharedHistory $review.Context.Uuid 'older message' $testHistoryRoot)
    [void](& $addSharedHistory $review.Context.Uuid $message $testHistoryRoot)
    $historyEntries = @(Get-TortoiseCommitHistory $review.Context.Uuid $testHistoryRoot)
    Assert-Equal $historyEntries.Count 2 'shared history contains both entries'
    Assert-Equal $historyEntries[0] $message 'latest history entry preserves Unicode and line breaks'
    Assert-Equal $historyEntries[1] 'older message' 'prior history remains available'
    Assert-Equal @(Get-TortoiseCommitHistory ([Guid]::NewGuid().ToString()) $testHistoryRoot).Count 0 'other repository history is isolated'
} finally {
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($testHistoryRoot, $false)
}
Assert-Equal (@($review.Groups | ForEach-Object { $_.Entries } | Where-Object RelativePath -eq 'B\file.txt')[0].Changelist) '' 'ungrouped file remains ungrouped'
$reviewA = $request.SelectedGroups[0].Entries[0]
$reviewB = $review.Groups | ForEach-Object Entries | Where-Object RelativePath -eq 'B\file.txt'
Assert-Rejected { Set-SyncCommitChangelist $request $review.Context @($reviewA, $review.Unversioned[0]) '拒绝混合选择' } '版本控制' 'mixed unversioned and versioned selection is rejected before grouping'
Set-SyncCommitChangelist $request $review.Context @($reviewA, $reviewB) '- 中文分组'
$grouped = (New-SyncCommitReview $request).Groups | ForEach-Object Entries
Assert-Equal (($grouped.Changelist | Sort-Object -Unique) -join ',') '- 中文分组' 'create a Unicode SVN changelist and move multiple files'
Set-SyncCommitChangelist $request $review.Context @($reviewA) 'font'
Set-SyncCommitChangelist $request $review.Context @($reviewB) ''
$grouped = (New-SyncCommitReview $request).Groups | ForEach-Object Entries
Assert-Equal ($grouped | Where-Object RelativePath -eq 'A\file.txt').Changelist 'font' 'move one file to an existing changelist'
Assert-Equal ($grouped | Where-Object RelativePath -eq 'B\file.txt').Changelist '' 'remove the changelist from one file'
Assert-Equal (Get-TestHead) $head 'opening then abandoning review performs no commit'

# Simulate another repository commit after our receipt was issued.
$script:NativeSvn = ${function:Invoke-Svn}
$script:InsertConcurrentCommit = $true
$script:ReceiptTest = ''
$script:CommitAudit = $null
$script:UpdateJustBeforeCommit = ''
function Invoke-Svn([string[]]$Arguments, [switch]$InvariantOutput, [string[]]$CommitTargets, [string]$WorkingDirectory) {
    if ($null -ne $script:CommitAudit) { $script:CommitAudit.Add($Arguments) }
    if ($Arguments[0] -eq 'commit' -and $InvariantOutput) {
        if ($script:ReceiptTest -eq 'fail') { throw 'simulated commit failure' }
        if ($script:ReceiptTest -eq 'ambiguous') { return "Committed revision 123.`r`nCommitted revision 124." }
        if ($script:ReceiptTest -eq 'missing') { return 'Committing transaction...' }
        if ($script:UpdateJustBeforeCommit) {
            [void](& $script:NativeSvn -Arguments @('update', '--accept', 'postpone', ($script:UpdateJustBeforeCommit + '@')))
        }
    }
    $receipt = & $script:NativeSvn -Arguments $Arguments -InvariantOutput:$InvariantOutput -CommitTargets $CommitTargets -WorkingDirectory $WorkingDirectory
    if ($Arguments[0] -eq 'commit' -and $InvariantOutput -and $script:InsertConcurrentCommit) {
        $script:InsertConcurrentCommit = $false
        [void](& $script:NativeSvn -Arguments @('mkdir', "$repoUrl/concurrent", '-m', 'concurrent'))
    }
    return $receipt
}
$script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
try {
    $result = Invoke-TrunkCommitAndSync $request
    $progress = $script:ProgressQueue.ToArray()
} finally { $script:ProgressQueue = $null }
Assert-Equal $result.Error '' 'reviewed trunk commit and branch sync succeeds'
Assert-Equal $progress[0].Stage '正在核对主干改动' 'path review is the first commit stage'
Assert-Equal $progress[0].CommitProgress $true 'path review uses determinate progress'
$commitProgress = @($progress | Where-Object { $_.CommitProgress -and $_.Total })
Assert-Equal (($commitProgress.Completed | Select-Object -Unique) -join ',') '0,1,2' 'one selected path and the confirmed receipt contribute one step each'
Assert-Equal (($commitProgress.Total | Select-Object -Unique) -join ',') '2' 'unselected changes are excluded from the commit total'
Assert-Equal $commitProgress[-1].Stage "主干已提交 r$($result.Revision)" 'only the confirmed revision completes trunk commit progress'
Assert-Equal (@($progress | Where-Object Stage -like '*等待 SVN 返回结果').Count -gt 0) $true 'actual commit output reports server confirmation'
Assert-Equal (@($progress | Where-Object Stage -like '*正在分析分支').Count -eq 1) $true 'sync reports branch analysis after receiving the revision'
Assert-Equal (@($progress | Where-Object Stage -eq '正在更新分支模块').Count -eq 1) $true 'sync reports the optional branch update'
$branchProgress = @($progress | Where-Object { !$_.CommitProgress })
Assert-Equal (($branchProgress | Select-Object -Skip 1 | ForEach-Object Total | Select-Object -Unique) -join ',') '10' 'branch update, preview and merge share a single step total'
Assert-Equal ($branchProgress.Completed -join ',') '0,1,2,3,4,5,6,6,7,8,9,10' 'branch progress only advances after each completed step'
Assert-Equal (($branchProgress | Where-Object { $_.Total -gt 0 -and $_.Completed -eq $_.Total } | ForEach-Object Stage) -join ',') '分支同步完成' 'branch progress reaches 100% only after sync succeeds'
Assert-Equal ([long](Get-TestHead)) ($result.Revision + 1) 'workflow uses exact receipt despite concurrent commit'
Assert-Equal ($result.ChangedModules -join ',') 'A' 'only changed module is handed to branch commit'
Assert-Equal ([IO.File]::ReadAllText("$branch/A/file.txt")) "sync change`n" 'selected file merged to branch'
$syncProps = (Get-PropertySnapshot "$branch/A/file.txt" 'empty')[[IO.Path]::GetFullPath("$branch/A/file.txt")]
Assert-Equal $syncProps.Count 1 'sync filters other properties from the branch target'
Assert-Equal ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($syncProps['svn:mime-type']))) 'text/plain' 'sync keeps the selected SVN MIME change'
Assert-Equal ([IO.File]::ReadAllText("$branch/B/file.txt")) "base`n" 'unselected file not merged'
Assert-Equal (Run-SyncTestSvn -ArgsList @('cat', "$repoUrl/trunk/B/file.txt")) "base`n" 'unselected file not committed'
Assert-Equal @(Get-SvnStatus "$trunk/A/unversioned.txt")[0].'wc-status'.GetAttribute('item') 'unversioned' 'sync does not stage the visible unversioned file'
Assert-Equal $result.Message "$message`r`n(r$($result.Revision))" 'multiline Unicode description is prefill-ready'
Assert-Equal $script:History[0] $result.Message 'prefill and Log History receive identical text'

$head = Get-TestHead
[void](Set-TestSelection $request @('B\file.txt') 'Validate reviewed path')
[IO.File]::WriteAllText("$trunk/B/file.txt", "edited after review`n")
Assert-Rejected { Invoke-TrunkCommitAndSync $request } '已变化' 'changed trunk file requires a new review'
[void](Set-TestSelection $request @('B\file.txt') 'Validate commit receipt')
$historyBeforeFailure = $script:History.Count
try {
    foreach ($scenario in @('fail', 'ambiguous', 'missing')) {
        $script:ReceiptTest = $scenario
        $script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
        $expectedError = if ($scenario -eq 'fail') { 'simulated commit failure' } else { '无法从 SVN 回执确认' }
        Assert-Rejected { Invoke-TrunkCommitAndSync $request } $expectedError "$scenario commit stops the workflow"
        $unexpected = @($script:ProgressQueue.ToArray() | Where-Object { !$_.CommitProgress -or ($_.Total -gt 0 -and $_.Completed -eq $_.Total) })
        Assert-Equal $unexpected.Count 0 "$scenario commit never reports 100% or begins branch sync"
    }
} finally {
    $script:ReceiptTest = ''
    $script:ProgressQueue = $null
}
Assert-Equal $script:History.Count ($historyBeforeFailure + 3) 'each unsuccessful trunk commit saves one history entry'
Assert-Equal $script:History[$historyBeforeFailure] $request.Message 'failed trunk commit saves the draft without a revision'
Assert-Equal (Get-TestHead) $head 'rejected attempts did not create a revision'

# Leave the successful fixture in place for real TortoiseSVN prefill inspection.
$conflictBranch = Join-Path $root '冲突 分支'
[void](Run-SyncTestSvn -ArgsList @('checkout', "$repoUrl/branches/release", $conflictBranch))
$conflictRequest = $request.Clone()
$conflictRequest.Branch = $conflictBranch
$conflictRequest.AllowLocalChanges = $true
[IO.File]::WriteAllText("$conflictBranch/B/file.txt", "existing branch edit`n")
[void](Set-TestSelection $conflictRequest @('B\file.txt') 'Conflict scenario')
$historyBeforeConflict = $script:History.Count
$conflict = Invoke-TrunkCommitAndSync $conflictRequest
Assert-Equal ($conflict.Error -match '预演未通过') $true 'preview conflict stops the real merge'
Assert-Equal $conflict.ChangedModules.Count 0 'preview conflict returns no branch commit scope'
Assert-Equal $script:History.Count ($historyBeforeConflict + 1) 'sync preview failure after trunk commit records history'
Assert-Equal $script:History[$historyBeforeConflict] "Conflict scenario`r`n(r$($conflict.Revision))" 'sync preview failure records the committed revision'
Assert-Equal ([IO.File]::ReadAllText("$conflictBranch/B/file.txt")) "existing branch edit`n" 'branch local edit preserved'
Assert-Equal ([long](Get-TestHead)) $conflict.Revision 'committed trunk revision is reported despite branch conflict'

$continueTrunk = Join-Path $root '保留冲突 主干'
$continueBranch = Join-Path $root '保留冲突 分支'
$continueSourceUrl = "$repoUrl/branches/continue-trunk"
$continueUrl = "$repoUrl/branches/continue-conflict"
[void](Run-SyncTestSvn -ArgsList @('copy', "$repoUrl/trunk", $continueSourceUrl, '-m', 'continue sync source fixture'))
[void](Run-SyncTestSvn -ArgsList @('copy', $continueSourceUrl, $continueUrl, '-m', 'continue sync target fixture'))
[void](Run-SyncTestSvn -ArgsList @('checkout', $continueSourceUrl, $continueTrunk))
[void](Run-SyncTestSvn -ArgsList @('checkout', $continueUrl, $continueBranch))
$continueRequest = $conflictRequest.Clone()
$continueRequest.Trunk = $continueTrunk
$continueRequest.Branch = $continueBranch
$continueRequest.ContinueOnConflict = $true
[IO.File]::WriteAllText("$continueBranch/A/file.txt", "conflicting branch edit`n")
[IO.File]::WriteAllText("$continueTrunk/A/file.txt", "incoming conflict`n")
[IO.File]::WriteAllText("$continueTrunk/B/file.txt", "incoming clean edit`n")
[void](Set-TestSelection $continueRequest @('A\file.txt', 'B\file.txt') 'Continue past branch conflict')
$historyBeforeConflict = $script:History.Count
$script:ProgressQueue = [Collections.Concurrent.ConcurrentQueue[object]]::new()
try {
    $continuedSync = Invoke-TrunkCommitAndSync $continueRequest
    $continuedProgress = $script:ProgressQueue.ToArray()[-1]
} finally { $script:ProgressQueue = $null }
Assert-Equal $continuedSync.Error '' 'sync proceeds through preview conflicts to the real merge'
Assert-Equal ($continuedProgress.Completed -lt $continuedProgress.Total) $true 'branch progress stays below 100% when conflicts remain'
Assert-Equal ($continuedSync.Analysis.Rows.Status -join ',') '有冲突待处理,合并完成' 'sync reports the conflict and subsequent completed module'
Assert-Equal $continuedSync.ConflictPaths.Count 1 'sync reports exactly one actual conflict path'
Assert-Equal ($continuedSync.ConflictPaths[0] -like '*A*file.txt') $true 'sync conflict summary identifies the conflicted file'
Assert-Equal ([IO.File]::ReadAllText("$continueBranch/B/file.txt")) "incoming clean edit`n" 'sync applies clean files in later modules'
Assert-Equal $continuedSync.ChangedModules.Count 0 'sync with conflicts exposes no branch commit scope'
Assert-Equal ([long](Get-TestHead)) $continuedSync.Revision 'sync with conflicts creates only the trunk revision'
Assert-Equal $script:History.Count ($historyBeforeConflict + 1) 'sync with conflicts saves history once'
Assert-Equal $continuedSync.Message "Continue past branch conflict`r`n(r$($continuedSync.Revision))" 'sync with conflicts preserves original message and revision'

# Verify directory adds and moves are reviewed as indivisible groups.
[void](Run-SyncTestSvn -ArgsList @('revert', '-R', "$trunk/B"))
[void](Run-SyncTestSvn -ArgsList @('update', $trunk))
[void][IO.Directory]::CreateDirectory("$trunk/A/新目录")
[IO.File]::WriteAllText("$trunk/A/新目录/文件@2.txt", 'added')
[void](Run-SyncTestSvn -ArgsList @('add', "$trunk/A/新目录"))
[void](Run-SyncTestSvn -ArgsList @('move', "$trunk/B/file.txt", "$trunk/A/moved.txt"))
$review = Set-TestSelection $request @('A\新目录', 'A\moved.txt') '结构变更'
Assert-Equal $request.SelectedGroups.Count 2 'directory and move produce two groups'
foreach ($group in $request.SelectedGroups) { Assert-Equal $group.Entries.Count 2 'group includes dependent path' }
$structuralEntries = @($review.Groups | ForEach-Object Entries)
$newFile = $structuralEntries | Where-Object RelativePath -eq 'A\新目录\文件@2.txt'
$deletedFile = $structuralEntries | Where-Object RelativePath -eq 'B\file.txt'
Assert-Equal $newFile.HasBase $false 'plain addition has no BASE'
Assert-Equal $deletedFile.HasRepositoryHistory $true 'scheduled deletion retains repository history'
Assert-Equal (Get-SyncCommitFileActions @($newFile)).diff $true 'added files can open the diff viewer without BASE'
Assert-Equal (Get-SyncCommitFileActions @($deletedFile)).diff $true 'deleted files can open the diff viewer without a working file'
Assert-Equal (Get-SyncCommitFileActions @($newFile, $deletedFile)).diff $false 'diff still requires a single file'
Set-SyncCommitChangelist $request $review.Context @($newFile,$deletedFile) '结构改动'
$grouped = (New-SyncCommitReview $request).Groups | ForEach-Object Entries
Assert-Equal @($grouped | Where-Object Changelist -eq '结构改动').Count 2 'changelist supports a moved deletion and a new file with an at-sign'
$structuralRevision = Invoke-ReviewedTrunkCommit $request
Assert-Equal (Run-SyncTestSvn -ArgsList @('cat', "$repoUrl/trunk/A/新目录/文件%402.txt@")) 'added' 'UTF-8 targets with at-sign commit successfully'
Assert-Equal (Run-SyncTestSvn -ArgsList @('cat', "$repoUrl/trunk/A/moved.txt")) "edited after review`n" 'move destination retains committed file content'
Assert-Rejected { Run-SyncTestSvn -ArgsList @('cat', "$repoUrl/trunk/B/file.txt") } 'not found|path not found|E160013|W160013' 'move source removed'
Assert-Equal ([long](Get-TestHead)) $structuralRevision 'structural groups committed in one revision'

# A copied tree carries its versioned descendants, and a scheduled directory
# deletion must stay a single selection with its affected paths.
[void](Run-SyncTestSvn -ArgsList @('update', $trunk))
[void](Run-SyncTestSvn -ArgsList @('copy', "$trunk/A/新目录", "$trunk/A/副本"))
[void](Run-SyncTestSvn -ArgsList @('delete', "$trunk/A/新目录"))
[void](Set-TestSelection $request @('A\副本', 'A\新目录') '复制与删除目录')
[void](Invoke-ReviewedTrunkCommit $request)
Assert-Equal (Run-SyncTestSvn -ArgsList @('cat', "$repoUrl/trunk/A/副本/文件%402.txt@")) 'added' 'directory copy keeps versioned descendants'
Assert-Rejected { Run-SyncTestSvn -ArgsList @('info', "$repoUrl/trunk/A/新目录") } 'not found|non-existent|E160013|W170000' 'directory deletion includes descendants'

[void](Run-SyncTestSvn -ArgsList @('update', $trunk))
[void](Run-SyncTestSvn -ArgsList @('propset', 'custom:sync-test', 'example', "$trunk/A"))
$historyCount = $script:History.Count
[void](Run-SyncTestSvn -ArgsList @('commit', '-m', 'record successful fixture sync', "$branch/A"))
$noOpBranch = Join-Path $root '属性 分支'
[void](Run-SyncTestSvn -ArgsList @('checkout', "$repoUrl/branches/release", $noOpBranch))
$noOpRequest = $request.Clone()
$noOpRequest.Branch = $noOpBranch
[void](Set-TestSelection $noOpRequest @('A') '属性专用提交')
$noOp = Invoke-TrunkCommitAndSync $noOpRequest
Assert-Equal $noOp.Error '' 'non-MIME property-only merge completes in MIME-only mode'
Assert-Equal $noOp.ChangedModules.Count 0 'no actual branch changes means no branch commit window'
Assert-Equal $script:History.Count $historyCount 'no branch change means no new history'

# Reproduce a late branch edit between the preview and the formal merge.
$script:NativeModuleMerge = ${function:Invoke-ModuleMerge}
function Invoke-ModuleMerge($Analysis, $Selected, $DryRun, $ExcludeUnmatched, $AllowLocalChanges, $PropertyMergeMode, $UpdateBeforeMerge = $false, $CommitMessage, [bool]$ContinueOnConflict = $false, $Progress) {
    if (!$DryRun) { [IO.File]::WriteAllText((Join-Path $Analysis.WorkingCopy 'A/file.txt'), "late branch edit`n") }
    & $script:NativeModuleMerge $Analysis $Selected $DryRun $ExcludeUnmatched $AllowLocalChanges $PropertyMergeMode $UpdateBeforeMerge $CommitMessage -ContinueOnConflict $ContinueOnConflict -Progress $Progress
}
[IO.File]::WriteAllText("$trunk/A/file.txt", "new trunk edit`n")
$noOpRequest.AllowLocalChanges = $true
[void](Set-TestSelection $noOpRequest @('A\file.txt') 'Conflict after preview')
$historyBeforeConflict = $script:History.Count
$lateConflict = Invoke-TrunkCommitAndSync $noOpRequest
Assert-Equal ($lateConflict.Error -match '分支合并未完成') $true "formal merge conflict after successful preview stops automatic flow: $($lateConflict.Error)"
Assert-Equal $lateConflict.ChangedModules.Count 0 'late conflict returns no branch dialog scope'
Assert-Equal $script:History.Count ($historyBeforeConflict + 1) 'formal sync failure records history once'
Assert-Equal $script:History[$historyBeforeConflict] "Conflict after preview`r`n(r$($lateConflict.Revision))" 'formal sync failure preserves the original commit message'
$conflicts = @(Get-SvnStatus "$noOpBranch/A" | Where-Object { $_.'wc-status'.GetAttribute('item') -eq 'conflicted' })
Assert-Equal $conflicts.Count 1 'formal merge conflict is left for manual resolution'

# Isolate new mainline preflight scenarios from the sync and branch fixtures.
$preflightTrunk = Join-Path $root '预检 主干'
$writer = Join-Path $root '另一个 主干'
[void](Run-SyncTestSvn -ArgsList @('copy', "$repoUrl/trunk/A/clean.txt", "$repoUrl/trunk/B/conflict.txt", '-m', 'baseline for preflight conflict'))
[void](Run-SyncTestSvn -ArgsList @('checkout', "$repoUrl/trunk", $preflightTrunk))
[void](Run-SyncTestSvn -ArgsList @('checkout', "$repoUrl/trunk", $writer))
$preflight = $request.Clone()
$preflight.Trunk = $preflightTrunk
$selectedPath = Join-Path $preflightTrunk 'A\file.txt'
$unselectedPath = Join-Path $preflightTrunk 'B\conflict.txt'

[void](Run-SyncTestSvn -ArgsList @('switch', "$repoUrl/branches/release/A/clean.txt", "$preflightTrunk/A/clean.txt"))
[IO.File]::WriteAllText("$preflightTrunk/A/clean.txt", 'switched edit')
[void](Set-TestSelection $preflight @('A\clean.txt') 'Reject a switched file')
$head = Get-TestHead
Assert-Rejected { Invoke-ReviewedTrunkCommit $preflight } '仓库或主干 URL 不匹配' 'selected switched file is rejected'
Assert-Equal (Get-TestHead) $head 'switched file does not create a revision'

[IO.File]::WriteAllText("$writer/B/conflict.txt", "repository edit to B`n")
[void](Run-SyncTestSvn -ArgsList @('commit', '-m', 'repository edit to B', "$writer/B/conflict.txt"))
[IO.File]::WriteAllText($unselectedPath, "local edit to B`n")
[void](Run-SyncTestSvn -ArgsList @('update', '--accept', 'postpone', $unselectedPath))
Assert-Equal (@(Get-SvnStatus $unselectedPath)[0].'wc-status'.GetAttribute('item')) 'conflicted' 'unselected path has an actual text conflict'
[IO.File]::WriteAllText($selectedPath, "submit only A`n")
[void](Set-TestSelection $preflight @('A\file.txt') 'Commit only the selected file')
$script:CommitAudit = New-Object 'System.Collections.Generic.List[string[]]'
$revision = Invoke-ReviewedTrunkCommit $preflight
$calls = $script:CommitAudit
$script:CommitAudit = $null
Assert-Equal (Get-TestHead) $revision 'selected file can be committed with a conflict elsewhere'
Assert-Equal (@(Get-SvnStatus $unselectedPath)[0].'wc-status'.GetAttribute('item')) 'conflicted' 'unselected conflict is preserved'
$statusCalls = @($calls | Where-Object { $_[0] -eq 'status' })
Assert-Equal $statusCalls.Count 2 'confirmation scans each configured module once'
Assert-Equal (($statusCalls | ForEach-Object { $_[-1] } | Sort-Object) -join '|') "$preflightTrunk\A@|$preflightTrunk\B@" 'status scans stay within configured modules'
Assert-Equal @($calls | Where-Object { $_[0] -eq 'info' -and $_ -contains 'infinity' }).Count 0 'confirmation never recursively enumerates SVN info'
$scopedInfo = @($calls | Where-Object { $_[0] -eq 'info' -and $_ -contains '--depth' })
Assert-Equal $scopedInfo.Count 1 'confirmation checks selected SVN info in one batch'
Assert-Equal ($scopedInfo[0] -join '|') "info|--xml|--depth|empty|$selectedPath@" 'batched info includes only the selected target'

[void](Run-SyncTestSvn -ArgsList @('update', "$writer/A/file.txt"))
[IO.File]::WriteAllText("$writer/A/file.txt", "repository edit to A`n")
[void](Run-SyncTestSvn -ArgsList @('commit', '-m', 'repository edit to A', "$writer/A/file.txt"))
[IO.File]::WriteAllText($selectedPath, "local edit to A`n")
[void](Set-TestSelection $preflight @('A\file.txt') 'Conflict just before commit')
$head = Get-TestHead
$historyCount = $script:History.Count
$script:UpdateJustBeforeCommit = $selectedPath
try {
    Assert-Rejected { Invoke-TrunkCommitAndSync $preflight } 'svn commit.*(?s:.*)E155015' 'SVN rejects an actual conflict in the commit target and stops sync'
} finally { $script:UpdateJustBeforeCommit = '' }
Assert-Equal (Get-TestHead) $head 'conflicted target creates no revision'
Assert-Equal $script:History.Count ($historyCount + 1) 'conflicted trunk commit saves only the draft'
Assert-Equal $script:History[$historyCount] $preflight.Message 'failed trunk commit keeps unversioned message for reuse'

$statsFolder = Join-Path $writer 'A\行数 测试'
[void][IO.Directory]::CreateDirectory($statsFolder)
$edited = Join-Path $statsFolder 'edited.txt'
$removed = Join-Path $statsFolder 'removed.txt'
$propertiesOnly = Join-Path $statsFolder 'property.txt'
$added = Join-Path $statsFolder '新增 @文字.txt'
$copied = Join-Path $statsFolder 'copied@file.txt'
$binary = Join-Path $statsFolder 'asset.bin'
[IO.File]::WriteAllText($edited, "keep`n-- old`n")
[IO.File]::WriteAllText($removed, "one`ntwo")
[IO.File]::WriteAllText($propertiesOnly, 'unchanged')
[void](Run-SyncTestSvn -ArgsList @('add', $statsFolder))
[void](Run-SyncTestSvn -ArgsList @('commit', '-m', 'line counts baseline', $statsFolder))
[IO.File]::WriteAllText($edited, "keep`n++ analogue of a diff header`nnew last line")
[IO.File]::WriteAllText($added, "one`ntwo")
[IO.File]::WriteAllBytes($binary, [byte[]]@(0, 1, 2))
[void](Run-SyncTestSvn -ArgsList @('add', ($added + '@'), $binary))
[void](Run-SyncTestSvn -ArgsList @('copy', $propertiesOnly, ($copied + '@')))
[void](Run-SyncTestSvn -ArgsList @('delete', $removed))
[void](Run-SyncTestSvn -ArgsList @('propset', 'svn:mime-type', 'application/octet-stream', $binary))
[void](Run-SyncTestSvn -ArgsList @('propset', 'test:line-count', 'property only', $propertiesOnly))
$lineStats = Get-SyncCommitLineChanges @($edited, $removed, $propertiesOnly, $added, $copied, $binary)
Assert-Equal $lineStats.Unavailable 0 'ordinary targets and filenames with spaces before at-signs can be counted'
Assert-Equal $lineStats.Values[$edited] '+2 / -1' 'count lines within hunks including text resembling a diff header'
Assert-Equal $lineStats.Values[$removed] '+0 / -2' 'count deleted text without a final newline'
Assert-Equal $lineStats.Values[$added] '+2 / -0' 'count added text without a final newline'
Assert-Equal $lineStats.Values[$copied] '+1 / -0' 'copied destination counts as an addition'
Assert-Equal $lineStats.Values[$propertiesOnly] '+0 / -0' 'property-only changes do not count as line edits'
Assert-Equal ($lineStats.Values.ContainsKey($binary)) $false 'binary diff has no line count'

$progressRequest = $request.Clone()
$progressRequest.Trunk = $writer
[void](Run-SyncTestSvn -ArgsList @('propset', 'test:commit-progress', 'directory property', $statsFolder))
[void](Set-TestSelection $progressRequest @('A\行数 测试', 'A\行数 测试\新增 @文字.txt', 'A\行数 测试\asset.bin') 'Commit progress fixture')
$script:ProgressQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
try {
    $progressRevision = Invoke-ReviewedTrunkCommit $progressRequest
    $lastPathProgress = @($script:ProgressQueue.ToArray() | Where-Object { $_.Total -gt 0 -and $_.Completed -lt $_.Total })[-1]
    Assert-Equal $lastPathProgress.Total 4 'three selected paths plus the receipt determine the total'
    Assert-Equal $lastPathProgress.Completed 3 'actual SVN reports the directory property, Unicode filename and binary addition'
    Assert-Equal ($script:ProgressQueue.ToArray())[-1].Stage "主干已提交 r$progressRevision" 'multiple paths still commit in one revision'
} finally { $script:ProgressQueue = $null }

# Pause SVN stdout before the receipt to exercise the same WinForms progress
# renderer while the worker is still waiting for more output.
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. "$PSScriptRoot\..\src\ui\Ui.Appearance.ps1"
Add-Type -TypeDefinition @'
using System.IO;
using System.Threading;

public sealed class SyncCommitTestReader : TextReader {
    private readonly string[] chunks;
    private readonly ManualResetEventSlim release;
    private int position;

    public SyncCommitTestReader(string[] chunks, ManualResetEventSlim release) {
        this.chunks = chunks;
        this.release = release;
    }

    public override int Read(char[] buffer, int index, int count) {
        if (position == chunks.Length) return 0;
        if (position == chunks.Length - 1) release.Wait();
        string chunk = chunks[position++];
        chunk.CopyTo(0, buffer, index, chunk.Length);
        return chunk.Length;
    }
}
'@
$commitTargets = @($added, $binary, $removed)
$chunks = @(
    'Send'
    "ing        A\行数 测试\新增 @文字.txt`r"
    "`nSending        $added`r`nAdding  (bin)  A/行数 测试/asset.bin`r`nReplacing      A\unselected.txt`r`nTransmitting fi"
    'le data .'
    "..done`r`nDeleting       $removed`r`nCommitting transaction...`r`nCommitted revision 123.`r`n"
)
$release = [Threading.ManualResetEventSlim]::new($false)
$reader = [SyncCommitTestReader]::new($chunks, $release)
$worker = [PowerShell]::Create()
$uiJob = @{ ProgressQueue = [Collections.Concurrent.ConcurrentQueue[object]]::new() }
$uiStatus = [Windows.Forms.Label]::new()
$uiBar = [Windows.Forms.ProgressBar]::new()
$uiPercent = [Windows.Forms.Label]::new()
$uiTimer = [Windows.Forms.Timer]::new()
$uiTimer.Interval = 20
$uiTimer.Add_Tick({ Update-OperationProgress $uiJob $uiStatus $uiBar $uiPercent })
try {
    $corePath = (Resolve-Path -LiteralPath "$PSScriptRoot\..\src\core\Merge.Core.ps1").Path
    [void]$worker.AddScript({
        param($CorePath, $Queue, $Reader, $Targets, $WorkingDirectory)
        $ErrorActionPreference = 'Stop'
        . $CorePath
        $script:ProgressQueue = $Queue
        Read-SvnCommitOutput $Reader $Targets $WorkingDirectory
    }).AddArgument($corePath).AddArgument($uiJob.ProgressQueue).AddArgument($reader).AddArgument($commitTargets).AddArgument($writer)
    $handle = $worker.BeginInvoke()
    $uiTimer.Start()
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($uiStatus.Text -notlike '*正在传输数据' -and !$handle.IsCompleted -and $wait.ElapsedMilliseconds -lt 5000) {
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 10
    }
    Assert-Equal $handle.IsCompleted $false 'the worker waits for SVN output while the UI timer runs'
    Assert-Equal $uiPercent.Text '50%' 'split notifications, duplicate paths and unrelated paths produce the expected percentage'
    Assert-Equal $uiStatus.Text 'SVN 已报告 2/3 项 · 正在传输数据' 'the status displays the current commit stage'
    Assert-Equal $uiBar.Value 50 'the bar reflects real notifications before the SVN process ends'
    Assert-Equal $uiBar.Style ([Windows.Forms.ProgressBarStyle]::Continuous) 'waiting for data preserves determinate progress'
    $release.Set()
    Assert-Equal @($worker.EndInvoke($handle))[0] ($chunks -join '') 'reading progress preserves the full SVN receipt'
    Update-OperationProgress $uiJob $uiStatus $uiBar $uiPercent
    Assert-Equal $uiPercent.Text '75%' 'raw receipt text alone cannot show 100%'
    $uiJob.ProgressQueue.Enqueue(@{ Stage = '主干已提交 r123'; Completed = 4; Total = 4; Module = ''; CommitProgress = $true })
    $uiJob.ProgressQueue.Enqueue(@{ Stage = '正在分析分支'; Completed = 0; Total = 0; Module = ''; CommitProgress = $false })
    Update-OperationProgress $uiJob $uiStatus $uiBar $uiPercent
    Assert-Equal $uiStatus.Text '主干已提交 r123 · 正在分析分支' 'the confirmed trunk result stays visible when branch analysis begins'
    Assert-Equal $uiPercent.Text '0%' 'branch analysis starts a new determinate percentage'
    Assert-Equal $uiBar.Style ([Windows.Forms.ProgressBarStyle]::Continuous) 'branch analysis never switches to marquee'
    $uiJob.ProgressQueue.Enqueue(@{ Stage = '合并中'; Completed = 1; Total = 2; Module = 'A'; CommitProgress = $false })
    Update-OperationProgress $uiJob $uiStatus $uiBar $uiPercent
    Assert-Equal $uiStatus.Text '主干已提交 r123 · 合并中 · 已完成 1/2 步 · 当前 A' 'the status shows the branch steps and current module'
    Assert-Equal $uiPercent.Text '50%' 'the percentage label follows branch progress'
    Assert-Equal $uiBar.Value 50 'the bar now shows branch step percentage'
} finally {
    $release.Set()
    $worker.Dispose()
    $reader.Dispose()
    $release.Dispose()
    $uiTimer.Dispose()
    $uiBar.Dispose()
    $uiPercent.Dispose()
    $uiStatus.Dispose()
}
