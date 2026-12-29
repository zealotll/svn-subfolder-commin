function Get-SyncCommitGroups($Request) {
    $root = [IO.Path]::GetFullPath($Request.Trunk).TrimEnd('\') + '\'
    $changes = @{}
    $unversioned = @{}
    $changelists = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($local in @(Get-CommitPaths $Request.Trunk $Request.Modules)) {
        foreach ($entry in @(Get-SvnStatus $local)) {
            $state = $entry.'wc-status'
            $item = $state.GetAttribute('item')
            $props = $state.GetAttribute('props')
            $path = [IO.Path]::GetFullPath($entry.GetAttribute('path'))
            $changelist = ''
            if ($entry.ParentNode.LocalName -eq 'changelist') {
                $changelist = $entry.ParentNode.GetAttribute('name')
                if ($changelist) { [void]$changelists.Add($changelist) }
            }
            if ($item -eq 'missing') { throw "主干路径丢失，请先修复或显式执行 SVN 删除：$path" }
            if ($item -eq 'unversioned') {
                if ($path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
                    $localItem = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
                    # SVN CLI reports directory junctions as unversioned entries.
                    # Skip these aliases so their target files only appear at the real paths.
                    if (!$localItem -or $localItem.LinkType -eq 'Junction') { continue }
                    $unversioned[$path] = [pscustomobject]@{
                        Path = $path
                        RelativePath = $path.Substring($root.Length)
                        State = $item
                        HasRepositoryHistory = $false
                        HasBase = $false
                        Properties = ''
                        Changelist = ''
                        Structural = $false
                        IsDirectory = $localItem.PSIsContainer
                    }
                }
                continue
            }
            if ($item -notin @('added', 'deleted', 'replaced', 'modified') -and $props -ne 'modified') { continue }
            if (!$path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or $path -match '[\r\n]') { throw "无法安全提交路径：$path" }
            $hash = if (Test-Path -LiteralPath $path -PathType Leaf) { (Get-FileHash -LiteralPath $path -ErrorAction Stop).Hash } else { '' }
            $propertySignature = if ($props -eq 'modified' -and $item -ne 'deleted') {
                Get-MergeChangeSnapshot @() (Get-PropertySnapshot $path 'empty')
            } else { '' }
            $peers = foreach ($attribute in @('moved-from', 'moved-to')) {
                $peer = $state.GetAttribute($attribute)
                if ($peer) {
                    if (![IO.Path]::IsPathRooted($peer)) { $peer = Join-Path $local $peer }
                    [IO.Path]::GetFullPath($peer)
                }
            }
            $attributes = @($state.Attributes | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" })
            $changes[$path] = [pscustomobject]@{
                Path = $path; RelativePath = $path.Substring($root.Length); State = $item; Properties = $props
                HasRepositoryHistory = $state.GetAttribute('copied') -eq 'true' -or ($item -ne 'added' -and $state.GetAttribute('revision') -match '^[1-9][0-9]*$')
                HasBase = $item -in @('normal', 'modified', 'replaced') -and $state.GetAttribute('revision') -match '^[1-9][0-9]*$'
                Changelist = $changelist
                Structural = $item -in @('added', 'deleted', 'replaced')
                Peers = @($peers); Signature = ($attributes -join "`n") + "`n$hash`n$propertySignature"
                # A directory delete applies to its subtree even at depth empty.
                IsDirectory = if ($item -eq 'deleted') { (Get-SvnInfo $path).Kind -eq 'dir' } else { Test-Path -LiteralPath $path -PathType Container }
            }
        }
    }

    # Build connected groups so moving a node or changing a directory cannot
    # leave its related versioned changes independently selectable.
    $links = @{}
    foreach ($path in $changes.Keys) { $links[$path] = New-Object 'System.Collections.Generic.List[string]' }
    foreach ($change in $changes.Values) {
        foreach ($peer in $change.Peers) {
            if (!$changes.ContainsKey($peer)) { throw "移动涉及清单外的路径，请补齐模块清单：$($change.Path) → $peer" }
            $links[$change.Path].Add($peer)
            $links[$peer].Add($change.Path)
        }
        $parent = [IO.Path]::GetDirectoryName($change.Path)
        while ($parent -and $parent.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            if ($changes.ContainsKey($parent) -and $changes[$parent].Structural -and $changes[$parent].IsDirectory) {
                $links[$change.Path].Add($parent)
                $links[$parent].Add($change.Path)
            }
            $parent = [IO.Path]::GetDirectoryName($parent)
        }
    }
    $visited = @{}
    $groups = @(foreach ($path in ($changes.Keys | Sort-Object)) {
        if ($visited.ContainsKey($path)) { continue }
        $queue = New-Object 'System.Collections.Generic.Queue[string]'
        $queue.Enqueue($path)
        $entries = while ($queue.Count) {
            $next = $queue.Dequeue()
            if ($visited.ContainsKey($next)) { continue }
            $visited[$next] = $true
            $changes[$next]
            foreach ($peer in $links[$next]) { $queue.Enqueue($peer) }
        }
        [pscustomobject]@{ Entries = @($entries | Sort-Object Path) }
    })
    [pscustomobject]@{ Groups = $groups; Unversioned = @($unversioned.Values); Changelists = @($changelists) }
}

function New-SyncCommitReview($Request) {
    $context = Get-WorkspaceContext $Request.Trunk $Request.Branch '主干 → 分支'
    $changes = Get-SyncCommitGroups $Request
    [pscustomobject]@{ Context = $context; Groups = $changes.Groups; Unversioned = $changes.Unversioned; Changelists = $changes.Changelists }
}

function ConvertFrom-SvnLineChanges([string]$Diff, [string[]]$Paths, [bool]$AllowOtherPaths = $false) {
    $counts = @{}
    foreach ($path in $Paths) { $counts[$path] = @{ Added = 0; Deleted = 0; Binary = $false } }
    $current = $null
    $inHunk = $false
    $reader = [IO.StringReader]::new($Diff)
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line.StartsWith('Index: ', [StringComparison]::Ordinal)) {
                $path = [IO.Path]::GetFullPath($line.Substring(7))
                if (!$AllowOtherPaths -and !$counts.ContainsKey($path)) { throw "差异输出包含未识别的路径：$path" }
                $current = $counts[$path]
                $inHunk = $false
            } elseif ($current) {
                if ($line.StartsWith('@@ ', [StringComparison]::Ordinal)) { $inHunk = $true }
                elseif ($inHunk) {
                    if ($line.StartsWith('+', [StringComparison]::Ordinal)) { $current.Added++ }
                    elseif ($line.StartsWith('-', [StringComparison]::Ordinal)) { $current.Deleted++ }
                } elseif ($line.StartsWith('Cannot display: file marked as a binary type.', [StringComparison]::Ordinal)) {
                    $current.Binary = $true
                }
            }
        }
    } finally { $reader.Dispose() }
    return $counts
}

function Get-SyncCommitLineChanges([string[]]$Paths) {
    $options = @('diff', '--internal-diff', '--ignore-properties', '--show-copies-as-adds',
        '--notice-ancestry', '-x', '-U0')
    $batches = New-Object 'System.Collections.Generic.List[hashtable]'
    $parents = @{}
    $batch = New-Object 'System.Collections.Generic.List[string]'
    $length = 0
    foreach ($path in $Paths) {
        # svn diff trims spaces immediately before @ in a direct file target.
        # Diff that parent at depth files and read only the requested entries.
        if ([IO.Path]::GetFileName($path) -match '\s@') {
            $parent = [IO.Path]::GetDirectoryName($path)
            if (!$parents.ContainsKey($parent)) { $parents[$parent] = New-Object 'System.Collections.Generic.List[string]' }
            $parents[$parent].Add($path)
            continue
        }
        $cost = (ConvertTo-NativeArgument $path).Length + 1
        if ($batch.Count -and $length + $cost -gt 29000) {
            $batches.Add(@{ Paths = $batch.ToArray(); Depth = 'empty'; Parent = '' })
            $batch.Clear()
            $length = 0
        }
        $batch.Add($path)
        $length += $cost
    }
    if ($batch.Count) { $batches.Add(@{ Paths = $batch.ToArray(); Depth = 'empty'; Parent = '' }) }
    foreach ($parent in $parents.Keys) {
        $batches.Add(@{ Paths = $parents[$parent].ToArray(); Depth = 'files'; Parent = $parent })
    }

    $values = @{}
    $unavailable = 0
    foreach ($entry in $batches) {
        try {
            $targets = if ($entry.Parent) { @($entry.Parent) } else { $entry.Paths }
            $diff = Invoke-Svn -Arguments ($options + @('--depth', $entry.Depth, '--') + $targets) -InvariantOutput
            $counts = ConvertFrom-SvnLineChanges $diff $entry.Paths ([bool]$entry.Parent)
            foreach ($path in $entry.Paths) {
                $count = $counts[$path]
                if (!$count.Binary) { $values[$path] = "+$($count.Added) / -$($count.Deleted)" }
            }
        } catch { $unavailable += $entry.Paths.Count }
    }
    return @{ Values = $values; Unavailable = $unavailable }
}

function Set-SyncCommitChangelist($Request, $Context, [object[]]$Entries, [string]$Name) {
    if (!$Entries.Count -or @($Entries | Where-Object { $_.IsDirectory -or $_.State -eq 'unversioned' }).Count) {
        throw '请选择已纳入 SVN 版本控制的文件。'
    }
    if ($Name -match '[\x00-\x1f]') { throw '分组名不能包含控制字符。' }
    $current = Get-WorkspaceContext $Request.Trunk $Request.Branch '主干 → 分支'
    if ($current.Uuid -cne $Context.Uuid -or $current.SourceUrl -cne $Context.SourceUrl -or
        $current.TargetUrl -cne $Context.TargetUrl) { throw '工作空间已变化，请重新打开同步提交。' }

    $modules = @(Get-CommitPaths $Request.Trunk $Request.Modules | ForEach-Object { $_.TrimEnd('\') + '\' })
    $targets = @(foreach ($entry in $Entries) {
        $path = [IO.Path]::GetFullPath($entry.Path)
        if (!@($modules | Where-Object { $path.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count) {
            throw "文件不在当前模块清单内：$path"
        }
        $path + '@'
    })
    $prefix = @('changelist', '--depth', 'empty', '--', $Name)
    if (!$Name) { $prefix = @('changelist', '--depth', 'empty', '--remove', '--') }
    $baseLength = (($prefix | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ').Length
    $batch = New-Object 'System.Collections.Generic.List[string]'
    $length = $baseLength
    foreach ($path in $targets) {
        $cost = (ConvertTo-NativeArgument $path).Length + 1
        if ($baseLength + $cost -gt 30000) { throw "分组命令过长：$path" }
        if ($length + $cost -gt 30000) {
            [void](Invoke-Svn -Arguments ($prefix + $batch.ToArray()))
            $batch.Clear()
            $length = $baseLength
        }
        $batch.Add($path)
        $length += $cost
    }
    [void](Invoke-Svn -Arguments ($prefix + $batch.ToArray()))
}

function Test-ReviewedTrunkTargets([string]$Trunk, $Context, [string[]]$Paths) {
    $root = [IO.Path]::GetFullPath($Trunk).TrimEnd('\') + '\'
    $pending = @{}
    foreach ($path in $Paths) { $pending[$path] = $true }
    $args = @('info', '--xml', '--depth', 'empty') + @($Paths | ForEach-Object { $_ + '@' })
    [xml]$info = Invoke-Svn -Arguments $args
    foreach ($entry in $info.SelectNodes('/info/entry')) {
        $path = [IO.Path]::GetFullPath($entry.GetAttribute('path'))
        if (!$pending.ContainsKey($path) -or !$path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            throw "SVN 返回了与待提交范围不符的路径：$path"
        }
        $relative = $path.Substring($root.Length).Replace('\', '/')
        $expected = Join-SvnUrl $Context.SourceUrl $relative
        $url = $entry.SelectSingleNode('url')
        $uuid = $entry.SelectSingleNode('repository/uuid')
        if (!$url -or !$uuid -or $uuid.InnerText -cne $Context.Uuid -or
            [Uri]::UnescapeDataString($url.InnerText) -cne [Uri]::UnescapeDataString($expected)) {
            throw "待提交路径的仓库或主干 URL 不匹配，可能已切换到其他分支：$path"
        }
        $pending.Remove($path)
    }
    if ($pending.Count) { throw "无法核对待提交路径的 SVN 信息：$($pending.Keys -join ', ')" }
}

function Invoke-ReviewedTrunkCommit($Request) {
    Write-OperationProgress '正在核对主干改动' -CommitProgress
    if (!$Request.SelectedGroups.Count -or [string]::IsNullOrWhiteSpace($Request.Message)) { throw '请选择主干改动并填写提交说明。' }
    $review = New-SyncCommitReview $Request
    if ($review.Context.Uuid -cne $Request.Context.Uuid -or $review.Context.SourceUrl -cne $Request.Context.SourceUrl -or
        $review.Context.TargetUrl -cne $Request.Context.TargetUrl) {
        throw '工作空间的 SVN 地址已变化，请重新确认提交。'
    }
    $selected = @{}
    foreach ($group in $Request.SelectedGroups) {
        foreach ($entry in $group.Entries) { $selected[$entry.Path] = $entry.Signature }
    }
    $targets = @(foreach ($group in $review.Groups) {
        if (!@($group.Entries | Where-Object { $selected.ContainsKey($_.Path) }).Count) { continue }
        foreach ($entry in $group.Entries) {
            if (!$selected.ContainsKey($entry.Path) -or $selected[$entry.Path] -cne $entry.Signature) {
                throw "主干改动已变化，请重新确认提交：$($entry.RelativePath)"
            }
            $entry.Path
        }
    })
    if ($targets.Count -ne $selected.Count) { throw '主干待提交路径已变化，请重新打开联动提交。' }

    $utf8 = [Text.UTF8Encoding]::new($false)
    $messageFile = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($messageFile, $Request.Message, $utf8)
        # SVN reads --targets files in the local code page on Windows.
        # Pass UTF-16 path arguments directly and keep the submit atomic.
        $args = @('commit', '--depth', 'empty', '--file', $messageFile, '--encoding', 'UTF-8') + @($targets | ForEach-Object { $_ + '@' })
        if ((($args | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ').Length -gt 30000) {
            throw '所选路径超过 Windows 单次命令长度限制。请选择较少的改动组再提交。'
        }
        Test-ReviewedTrunkTargets $Request.Trunk $review.Context $targets
        $total = $targets.Count + 1
        Write-OperationProgress '等待 SVN 响应' -Total $total -CommitProgress
        Write-MergeLog "正在向主干提交 $($targets.Count) 个确认路径…"
        try {
            $receipt = Invoke-Svn -Arguments $args -InvariantOutput -CommitTargets $targets -WorkingDirectory ([IO.Path]::GetFullPath($Request.Trunk))
        } catch {
            throw "未能确认主干提交成功，分支同步已停止。请先核对主干提交结果。`r`n$($_.Exception.Message)"
        }
        Write-MergeLog $receipt
        $matches = [regex]::Matches($receipt, '(?m)^Committed revision ([1-9][0-9]*)\.\r?$')
        if ($matches.Count -ne 1) {
            throw "无法从 SVN 回执确认本次主干提交的版本。请先核对主干是否已提交，再手动同步分支。`r`n$receipt"
        }
        $revision = [long]$matches[0].Groups[1].Value
        Write-OperationProgress "主干已提交 r$revision" $total $total -CommitProgress
        return $revision
    } finally {
        [IO.File]::Delete($messageFile)
    }
}

function Invoke-TrunkCommitAndSync($Request) {
    $continueOnConflict = [bool]$Request['ContinueOnConflict']
    try { $revision = Invoke-ReviewedTrunkCommit $Request }
    catch {
        if (![string]::IsNullOrWhiteSpace($Request.Message)) {
            Write-TortoiseMergeHistory $Request.Context $Request.Message
        }
        throw
    }
    Write-MergeLog "主干已提交 r$revision，正在分析分支…"
    $result = [pscustomobject]@{ Revision = $revision; Analysis = $null; Error = ''; ChangedModules = @(); Message = ''; ConflictPaths = @() }
    $phase = '分析分支'
    try {
        Write-OperationProgress '正在分析分支'
        $context = Get-WorkspaceContext $Request.Trunk $Request.Branch '主干 → 分支'
        if ($context.SourceUrl -cne $Request.Context.SourceUrl -or $context.TargetUrl -cne $Request.Context.TargetUrl) {
            throw '工作空间的 SVN 地址已变化。'
        }
        $analysis = New-MergeAnalysis $context.WorkingCopy $context.SourceUrl "$revision" $Request.Modules $context.Direction
        $result.Analysis = $analysis
        if (!$analysis.Rows.Count -or $analysis.Unmatched.Count -or @($analysis.Rows | Where-Object Blocked).Count) {
            foreach ($path in $analysis.Unmatched) { Write-MergeLog "未匹配路径：$($path.Path)" }
            foreach ($row in $analysis.Rows | Where-Object Blocked) { Write-MergeLog "$($row.Path)：$($row.Blocked)" }
            throw '该版本包含未匹配路径或无法同步的模块，或在当前清单内没有改动。请核对日志和模块清单。'
        }
        $modules = @($analysis.Rows | ForEach-Object { $_.Path })
        # Each merge pass checks and processes every module, then summarizes the results.
        # Include branch analysis and the final sync check in the same total.
        $modulePasses = if ($Request.UpdateBeforeMerge) { 6 } else { 4 }
        $progress = @{ Completed = 1; Total = $modulePasses * $modules.Count + 4 }
        if ($Request.UpdateBeforeMerge) {
            $phase = '更新分支'
            Test-MergeTargets $analysis $modules $Request.AllowLocalChanges $progress '正在检查待更新的分支模块'
            foreach ($module in $modules) {
                Write-OperationProgress '正在更新分支模块' $progress.Completed $progress.Total $module
                Update-MergeModule $analysis $module $true
                $progress.Completed++
            }
        }
        $phase = '分支预演'
        $preview = Invoke-ModuleMerge $analysis $modules $true $false $Request.AllowLocalChanges $Request.PropertyMergeMode -ContinueOnConflict $continueOnConflict -Progress $progress
        if ($preview.Error) { throw "分支预演未通过：$($preview.Error)" }
        $phase = '分支合并'
        $merge = Invoke-ModuleMerge $analysis $modules $false $false $Request.AllowLocalChanges $Request.PropertyMergeMode $false $Request.Message -ContinueOnConflict $continueOnConflict -Progress $progress
        $result.Message = $merge.HistoryMessage
        $result.ConflictPaths = $merge.ConflictPaths
        if ($merge.Error) { throw "分支合并未完成：$($merge.Error)" }
        if ($result.ConflictPaths.Count) {
            Write-MergeLog "主干 r$revision 已提交。分支合并已执行，剩余 $($result.ConflictPaths.Count) 处冲突，请解决后提交分支。"
            return $result
        }
        if ($merge.ChangeCheckFailed) { throw '无法核对分支合并改动范围，请检查工作副本后手动提交。' }
        $result.ChangedModules = $merge.ChangedModules
        if (!$result.ChangedModules.Count) { Write-MergeLog "主干 r$revision 已提交。分支没有产生实际合并改动。" }
        Write-OperationProgress '分支同步完成' $progress.Total $progress.Total
    } catch {
        $result.Error = "主干已提交 r$revision，分支同步在「$phase」阶段停止。`r`n$($_.Exception.Message)"
        Write-MergeLog $result.Error
        if (!$result.Message) {
            $result.Message = New-MergeHistoryMessage @{ Source = $Request.Context.SourceUrl } @(@{ Revisions = @($revision) }) $Request.Message
            Write-TortoiseMergeHistory $Request.Context $result.Message
        }
    }
    return $result
}
