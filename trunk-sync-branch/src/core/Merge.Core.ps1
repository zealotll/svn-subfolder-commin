Set-StrictMode -Version 2.0

. "$PSScriptRoot\Merge.History.ps1"
. "$PSScriptRoot\Commit.Sync.ps1"

$script:PropertyMergeModeLabels = [ordered]@{
    MimeOnly = '仅 MIME 类型'
    None = '不合并属性'
    All = '合并全部属性'
}

function Write-MergeLog([string]$Message) {
    if ($script:LogQueue) { $script:LogQueue.Enqueue($Message) }
}

function Write-OperationProgress([string]$Stage, [int]$Completed = 0, [int]$Total = 0, [string]$Module, [switch]$CommitProgress) {
    if ($null -ne $script:ProgressQueue) {
        $script:ProgressQueue.Enqueue(@{
            Stage = $Stage; Completed = $Completed; Total = $Total; Module = $Module; CommitProgress = [bool]$CommitProgress
        })
    }
}

function ConvertTo-NativeArgument([string]$Value) {
    # CommandLineToArgvW quoting, including trailing backslashes.
    '"' + ([regex]::Replace(([regex]::Replace($Value, '(\\*)"', '$1$1\"')), '(\\+)$', '$1$1')) + '"'
}

function Read-SvnCommitOutput([IO.TextReader]$Reader, [string[]]$Targets, [string]$WorkingDirectory) {
    $pending = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($target in $Targets) { [void]$pending.Add($target) }
    $targetCount = $pending.Count
    $total = $targetCount + 1 # One step for the successful SVN receipt.
    $output = New-Object Text.StringBuilder
    $buffer = New-Object 'char[]' 4096
    $remainder = ''
    $stage = '等待 SVN 响应'
    while (($length = $Reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
        [void]$output.Append($buffer, 0, $length)
        $lines = ($remainder + [string]::new($buffer, 0, $length)) -split '[\r\n]'
        $remainder = $lines[-1]
        $lastStage = $stage
        $lastPendingCount = $pending.Count
        for ($index = 0; $index -lt $lines.Count - 1; $index++) {
            switch -CaseSensitive -Regex ($lines[$index]) {
                '^(?:Adding(?: {1,2}\(bin\))?|Sending|Deleting|Replacing) +(?<path>.+)$' {
                    $stage = '正在处理提交项'
                    try {
                        $path = [IO.Path]::GetFullPath([IO.Path]::Combine($WorkingDirectory, $Matches.path))
                        [void]$pending.Remove($path)
                    } catch {
                        # A path notification that cannot be decoded must not interrupt the commit.
                    }
                }
                '^Transmitting file data' { $stage = '正在传输数据' }
                '^(Committing transaction|Committed revision)' { $stage = '等待 SVN 返回结果' }
            }
        }
        # Win32 SVN can flush the transmission marker and dots before the line ends.
        if ($remainder.StartsWith('Transmitting file data', [StringComparison]::Ordinal)) {
            $stage = '正在传输数据'
        }
        if ($stage -ne $lastStage -or $pending.Count -ne $lastPendingCount) {
            Write-OperationProgress $stage ($targetCount - $pending.Count) $total -CommitProgress
        }
    }
    return $output.ToString()
}

function Invoke-Svn([string[]]$Arguments, [switch]$InvariantOutput, [string[]]$CommitTargets, [string]$WorkingDirectory) {
    $exe = Get-Command svn.exe -ErrorAction Stop
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe.Source
    $psi.Arguments = ((@('--non-interactive') + $Arguments | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ')
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($InvariantOutput) {
        $psi.EnvironmentVariables['LC_ALL'] = 'C'
        $psi.EnvironmentVariables['LANGUAGE'] = 'C'
    }
    $psi.StandardOutputEncoding = [Text.Encoding]::Default
    if ($Arguments -contains '--xml') { $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding }
    $psi.StandardErrorEncoding = [Text.Encoding]::Default
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try {
        [void]$p.Start()
        $stderr = $p.StandardError.ReadToEndAsync()
        if ($CommitTargets -and $null -ne $script:ProgressQueue) {
            $output = Read-SvnCommitOutput $p.StandardOutput $CommitTargets $psi.WorkingDirectory
        } else {
            $output = $p.StandardOutput.ReadToEndAsync().GetAwaiter().GetResult()
        }
        $p.WaitForExit()
        $errorText = $stderr.Result
        if ($p.ExitCode -ne 0) { throw "svn $($Arguments[0]) 失败 ($($p.ExitCode))：`r`n$output`r`n$errorText" }
        if ($errorText) { Write-MergeLog $errorText }
        return $output
    } finally { $p.Dispose() }
}

function Get-Revisions([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { throw '请先选择或输入要合并的版本号。' }
    $values = New-Object 'System.Collections.Generic.SortedSet[long]'
    foreach ($token in (($Text.Trim() -replace '(?i)r(?=\d)', '') -split '[,;\s]+')) {
        if ($token -notmatch '^(\d+)(?:-(\d+))?$') { throw 'revision 格式错误，例如：123、123,125、123-130。' }
        $first = [long]$Matches[1]
        $last = $first
        if ($Matches[2]) { $last = [long]$Matches[2] }
        if ($first -lt 1 -or $last -lt $first -or $last - $first -gt 9999) { throw 'revision 必须为正数，范围递增，单次最多 10000 个。' }
        for ($r = $first; $r -le $last; $r++) { [void]$values.Add($r) }
        if ($values.Count -gt 10000) { throw '单次最多 10000 个 revision。' }
    }
    return @($values)
}

function Get-ModulePaths([string[]]$Paths) {
    $result = @()
    foreach ($path in $Paths) {
        $s = $path.Trim().Replace('\', '/').TrimEnd('/')
        if (!$s -or $s.StartsWith('/') -or $s -match '[:*?"<>|]' -or @($s.Split('/') | Where-Object { $_ -in @('', '.', '..') -or $_ -match '[. ]$' }).Count) {
            throw "模块必须是分支下的有效相对目录，不能是根目录：$path"
        }
        foreach ($other in $result) {
            if ($s -ieq $other -or $s.StartsWith($other + '/', [StringComparison]::OrdinalIgnoreCase) -or $other.StartsWith($s + '/', [StringComparison]::OrdinalIgnoreCase)) {
                throw "模块重复或父子重叠：$s / $other"
            }
        }
        $result += $s
    }
    if (!$result.Count) { throw '请至少配置一个模块。' }
    return $result
}

function Join-SvnUrl([string]$Base, [string]$Relative) {
    $Base.TrimEnd('/') + '/' + (($Relative.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/')
}

function Get-CommitPaths([string]$WorkingCopy, [string[]]$Modules) {
    if ([string]::IsNullOrWhiteSpace($WorkingCopy)) { throw '请先选择本地分支目录。' }
    $root = [IO.Path]::GetFullPath($WorkingCopy).TrimEnd('\')
    foreach ($module in @(Get-ModulePaths $Modules)) {
        $path = [IO.Path]::GetFullPath((Join-Path $root $module.Replace('/', '\')))
        if (!$path.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { throw "提交目录超出本地分支：$module" }
        if (!(Test-Path -LiteralPath $path -PathType Container)) { throw "提交目录不存在：$path" }
        $path
    }
}

function Get-TortoiseProcPath {
    $command = Get-Command TortoiseProc.exe -ErrorAction SilentlyContinue
    $exe = if ($command) { $command.Source } else { Join-Path $env:ProgramFiles 'TortoiseSVN\bin\TortoiseProc.exe' }
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw '未找到 TortoiseProc.exe，请安装 TortoiseSVN。' }
    return $exe
}

function Open-ModuleCommit([string]$WorkingCopy, [string[]]$Modules, [string]$Message) {
    $paths = @(Get-CommitPaths $WorkingCopy $Modules)
    $exe = Get-TortoiseProcPath
    $arguments = '/command:commit /path:' + (ConvertTo-NativeArgument ($paths -join '*'))
    if ($arguments.Length -gt 30000) { throw '模块路径过多，超过命令行长度限制，请减少模块数量。' }
    # The user submits in TortoiseSVN.
    if (!$Message) {
        Start-Process -FilePath $exe -ArgumentList $arguments -ErrorAction Stop
    } else {
        $messageFile = [IO.Path]::GetTempFileName()
        try {
            [IO.File]::WriteAllText($messageFile, $Message, [Text.UTF8Encoding]::new($false))
            $arguments += ' /logmsgfile:' + (ConvertTo-NativeArgument $messageFile)
            Start-Process -FilePath $exe -ArgumentList $arguments -Wait -ErrorAction Stop
        } finally { [IO.File]::Delete($messageFile) }
    }
    return $paths
}

function Get-SvnInfo([string]$Target) {
    [xml]$xml = Invoke-Svn -Arguments @('info', '--xml', ($Target + '@'))
    $e = $xml.info.entry
    [pscustomobject]@{ Url = [string]$e.url; Root = [string]$e.repository.root; Uuid = [string]$e.repository.uuid; Kind = [string]$e.kind }
}

function Get-WorkspaceInfo([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or !(Test-Path -LiteralPath $Path -PathType Container)) { throw '请选择有效的本地工作空间目录。' }
    [xml]$xml = Invoke-Svn -Arguments @('info', '--xml', ([IO.Path]::GetFullPath($Path) + '@'))
    $entry = $xml.SelectSingleNode('/info/entry')
    if ($null -eq $entry -or $entry.GetAttribute('kind') -ne 'dir') { throw '所选目录不是有效的 SVN 工作副本目录。' }
    $nav = $entry.CreateNavigator()
    [pscustomobject]@{ Path = [IO.Path]::GetFullPath($Path); Url = [string]$nav.Evaluate('string(url)'); Root = [string]$nav.Evaluate('string(repository/root)'); Uuid = [string]$nav.Evaluate('string(repository/uuid)'); Revision = $entry.GetAttribute('revision'); LastRevision = [string]$nav.Evaluate('string(commit/@revision)'); Author = [string]$nav.Evaluate('string(commit/author)'); Date = [string]$nav.Evaluate('string(commit/date)') }
}

function Get-WorkspaceContext([string]$Trunk, [string]$Branch, [string]$Direction) {
    $sourcePath = $Trunk; $targetPath = $Branch
    if ($Direction -eq '分支 → 主干') { $sourcePath = $Branch; $targetPath = $Trunk }
    $origin = Get-WorkspaceInfo $sourcePath
    $target = Get-WorkspaceInfo $targetPath
    if ($origin.Uuid -ne $target.Uuid -or $origin.Root -cne $target.Root -or $origin.Url -ceq $target.Url) { throw '源与目标必须是同一仓库内不同 URL 的工作空间。' }
    [pscustomobject]@{ Direction = $Direction; WorkingCopy = $target.Path; SourceUrl = $origin.Url; TargetUrl = $target.Url; Uuid = $origin.Uuid }
}

function Get-WorkspaceCommitPaths([string]$Path, [string[]]$Modules) {
    [void](Get-WorkspaceInfo $Path)
    $paths = @(Get-CommitPaths $Path $Modules)
    foreach ($modulePath in $paths) { [void](Get-WorkspaceInfo $modulePath) }
    return $paths
}

function Get-SourceSuggestion([string]$WorkingCopy, [string]$CurrentSource, [string]$Direction = '主干 → 分支') {
    $target = Get-SvnInfo $WorkingCopy
    if (![string]::IsNullOrWhiteSpace($CurrentSource)) {
        $candidate = Get-SvnInfo $CurrentSource.Trim()
        if ($candidate.Kind -ne 'dir' -or $candidate.Uuid -ne $target.Uuid -or $candidate.Root -cne $target.Root -or $candidate.Url -ceq $target.Url) {
            throw '当前源 URL 必须是同一仓库中的另一目录。原输入已保留，请手动核对。'
        }
        return [pscustomobject]@{ Url = $CurrentSource.Trim(); Message = '已校验并保留当前源 URL，未修改项目路径；请确认与本地目录层级对应。' }
    }
    if ($Direction -match '(?i)reverse|分支\s*.*主干') { return [pscustomobject]@{ Url = ''; Message = '反向合并无法从主干工作副本自动推断源分支 URL，请手动填写源分支 URL。' } }
    return [pscustomobject]@{ Url = (Join-SvnUrl $target.Root 'trunk'); Message = '已填入候选 trunk URL；无法仅根据仓库根目录推断项目层级，请补全对应的项目子路径。' }
}

function Get-Changes([string]$Source, [long[]]$Revisions) {
    $info = Get-SvnInfo $Source
    $sourcePath = [Uri]::UnescapeDataString(([Uri]$info.Url).AbsolutePath).Substring([Uri]::UnescapeDataString(([Uri]$info.Root).AbsolutePath).TrimEnd('/').Length).TrimEnd('/')
    if (!$sourcePath) { throw '源 URL 必须是主干或分支目录，不能是仓库根目录。' }
    $args = @('log', '--xml', '-v')
    foreach ($r in $Revisions) { $args += @('-r', "$r") }
    $args += ($info.Root + '@')
    [xml]$xml = Invoke-Svn $args
    foreach ($entry in @($xml.SelectNodes('/log/logentry'))) {
        foreach ($p in @($entry.SelectNodes('paths/path'))) {
            $full = $p.InnerText
            if ($full -cne $sourcePath -and !$full.StartsWith($sourcePath + '/', [StringComparison]::Ordinal)) { continue }
            $copy = $p.GetAttribute('copyfrom-path')
            $copyRelative = $null
            if ($copy.StartsWith($sourcePath + '/', [StringComparison]::Ordinal)) { $copyRelative = $copy.Substring($sourcePath.Length + 1) }
            [pscustomobject]@{
                Revision = [long]$entry.revision
                Path = $full.Substring($sourcePath.Length).TrimStart('/')
                Action = $p.GetAttribute('action')
                CopyFrom = $copyRelative
            }
        }
    }
}

function Get-RevisionLog([string]$Source, [int]$Limit = 200) {
    if ([string]::IsNullOrWhiteSpace($Source)) { throw '请先填写源主干 URL。' }
    if ($Limit -lt 1 -or $Limit -gt 1000) { $Limit = 200 }
    [xml]$xml = Invoke-Svn -Arguments @('log', '--xml', '-l', [string]$Limit, ($Source.TrimEnd('/') + '@'))
    foreach ($entry in @($xml.SelectNodes('/log/logentry'))) {
        # Revision properties may be absent (for example due to permissions).
        # XPath string() returns an empty string for missing nodes under StrictMode.
        $dateText = [string]$entry.CreateNavigator().Evaluate('string(date)')
        try { $dateText = ([DateTime]::Parse($dateText)).ToLocalTime().ToString('yyyy-MM-dd HH:mm') } catch { }
        [pscustomobject]@{
            Revision = [long]$entry.revision
            Author = [string]$entry.CreateNavigator().Evaluate('string(author)')
            Date = $dateText
            Message = ([string]$entry.CreateNavigator().Evaluate('string(msg)')).Trim()
        }
    }
}

function New-MergeAnalysis([string]$WorkingCopy, [string]$Source, [string]$RevisionText, [string[]]$Modules, [string]$Direction = '主干 → 分支') {
    $paths = @(Get-ModulePaths $Modules)
    $revs = @(Get-Revisions $RevisionText)
    $target = Get-SvnInfo $WorkingCopy
    $origin = Get-SvnInfo $Source
    if ($target.Kind -ne 'dir' -or $origin.Kind -ne 'dir' -or $target.Uuid -ne $origin.Uuid -or $target.Root -cne $origin.Root -or $target.Url -ceq $origin.Url) { throw '源与目标必须是同一仓库中的不同目录。' }
    Write-MergeLog '正在读取提交路径…'
    $changes = @(Get-Changes $Source $revs)
    $rows = @()
    foreach ($module in $paths) {
        $hits = @($changes | Where-Object { $_.Path -ceq $module -or $_.Path.StartsWith($module + '/', [StringComparison]::Ordinal) })
        $structural = @($changes | Where-Object { $_.Action -in @('A','D','R') -and ($_.Path -ceq $module -or !$_.Path -or $module.StartsWith($_.Path + '/', [StringComparison]::Ordinal)) })
        if (!$hits.Count -and !$structural.Count) { continue }
        $blocked = ''
        if ($structural.Count) { $blocked = '模块或祖先发生增删/替换；请配置仍存在的父目录模块。只能在根目录处理时需人工合并。' }
        $rows += [pscustomobject]@{ Path = $module; Revisions = @($hits | ForEach-Object { $_.Revision } | Sort-Object -Unique); Count = $hits.Count; Blocked = $blocked; Status = '未执行' }
    }
    $unmatched = @($changes | Where-Object {
        $change = $_
        !@($paths | Where-Object { $change.Path -ceq $_ -or $change.Path.StartsWith($_ + '/', [StringComparison]::Ordinal) }).Count
    })
    $warnings = @()
    foreach ($change in $changes) {
        if (!$change.CopyFrom) { continue }
        $from = @($paths | Where-Object { $change.CopyFrom -ceq $_ -or $change.CopyFrom.StartsWith($_ + '/', [StringComparison]::Ordinal) })
        $to = @($paths | Where-Object { $change.Path -ceq $_ -or $change.Path.StartsWith($_ + '/', [StringComparison]::Ordinal) })
        if (($from -join ',') -cne ($to -join ',')) { $warnings += "r$($change.Revision)：跨模块复制/移动 $($change.CopyFrom) → $($change.Path)，请检查两侧是否都应选择。" }
    }
    [pscustomobject]@{ Direction = $Direction; WorkingCopy = [IO.Path]::GetFullPath($WorkingCopy); Source = $origin.Url; TargetUrl = $target.Url; Repository = $target.Root; Uuid = $target.Uuid; Rows = $rows; Unmatched = $unmatched; Warnings = $warnings }
}

function Get-SvnStatus([string]$Path) {
    [xml]$xml = Invoke-Svn -Arguments @('status', '--xml', '--ignore-externals', ($Path + '@'))
    return @($xml.SelectNodes('//entry'))
}

function Test-MergeTargets($Analysis, [string[]]$Selected, [bool]$AllowLocalChanges = $false, $Progress, [string]$Stage) {
    foreach ($module in $Selected) {
        if ($Progress) { Write-OperationProgress $Stage $Progress.Completed $Progress.Total $module }
        $row = @($Analysis.Rows | Where-Object { $_.Path -ceq $module })
        if ($row.Count -ne 1 -or $row[0].Blocked) { throw "不可合并模块：$module $($row.Blocked)" }
        $local = Join-Path $Analysis.WorkingCopy $module.Replace('/', '\')
        if (!(Test-Path -LiteralPath $local -PathType Container)) { throw "目标目录不存在：$local" }
        $info = Get-SvnInfo $local
        if ($info.Uuid -ne $Analysis.Uuid -or [Uri]::UnescapeDataString($info.Url) -cne [Uri]::UnescapeDataString((Join-SvnUrl $Analysis.TargetUrl $module))) { throw "目标模块仓库或分支 URL 不匹配：$module" }
        $status = @(Get-SvnStatus $local)
        foreach ($entry in $status) {
            $state = $entry.'wc-status'
            $item = $state.GetAttribute('item')
            $props = $state.GetAttribute('props')
            $path = $entry.GetAttribute('path')
            if ($item -in @('conflicted', 'obstructed', 'incomplete', 'external') -or $props -eq 'conflicted' -or $state.GetAttribute('tree-conflicted') -eq 'true' -or $state.GetAttribute('switched') -eq 'true' -or $state.GetAttribute('wc-locked') -eq 'true') {
                throw "路径存在冲突、阻塞、切换或锁定状态，需先处理：$path ($item / $props)"
            }
            if ($item -in @('normal', 'none') -and $props -in @('none', 'normal', '')) { continue }
            if (!$AllowLocalChanges) { throw "存在本地改动：$path ($item / $props)。可勾选 [允许保留本地改动继续合并] 后预演。" }
            Write-MergeLog "保留本地状态：$path ($item / $props)；由 SVN 检测合并冲突。"
        }
        # Recursive info catches switched descendants even when clean.
        [xml]$tree = Invoke-Svn -Arguments @('info', '--xml', '--depth', 'infinity', ($local + '@'))
        foreach ($entry in @($tree.SelectNodes('/info/entry'))) {
            $physical = [IO.Path]::GetFullPath($entry.GetAttribute('path'))
            $relative = $physical.Substring([IO.Path]::GetFullPath($local).TrimEnd('\').Length).TrimStart('\').Replace('\', '/')
            $expected = $info.Url
            if ($relative) { $expected = Join-SvnUrl $expected $relative }
            if ([Uri]::UnescapeDataString([string]$entry.url) -cne [Uri]::UnescapeDataString($expected) -or [string]$entry.repository.uuid -ne $Analysis.Uuid) { throw "模块内存在切换路径：$physical" }
            if ($entry.SelectSingleNode('wc-info/depth') -and [string]$entry.'wc-info'.depth -ne 'infinity' -and $entry.kind -eq 'dir') { throw "模块是稀疏工作副本，请先补全：$physical" }
        }
        if ($Progress) { $Progress.Completed++ }
    }
}

function Get-PropertySnapshot([string]$Path, [string]$Depth = 'infinity') {
    [xml]$xml = Invoke-Svn -Arguments @('proplist', '--xml', '-v', '--depth', $Depth, ($Path + '@'))
    $snapshot = @{}
    foreach ($target in $xml.SelectNodes('/properties/target')) {
        $properties = @{}
        foreach ($property in $target.SelectNodes('property')) {
            $bytes = if ($property.GetAttribute('encoding') -eq 'base64') { [Convert]::FromBase64String($property.InnerText) } else { [Text.Encoding]::UTF8.GetBytes($property.InnerText) }
            $properties[$property.GetAttribute('name')] = [Convert]::ToBase64String($bytes)
        }
        $snapshot[[IO.Path]::GetFullPath($target.GetAttribute('path'))] = $properties
    }
    return $snapshot
}

function Restore-MergeProperties([string]$Path, $Before, [switch]$KeepMimeType) {
    $propertyConflicts = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($KeepMimeType) {
        foreach ($entry in @(Get-SvnStatus $Path)) {
            if ($entry.'wc-status'.GetAttribute('props') -eq 'conflicted') {
                [void]$propertyConflicts.Add([IO.Path]::GetFullPath($entry.GetAttribute('path')))
            }
        }
    }
    $after = Get-PropertySnapshot $Path
    foreach ($target in @(@($Before.Keys) + @($after.Keys) | Sort-Object -Unique)) {
        # Preserve the full property conflict on the affected node for SVN resolution.
        if ($propertyConflicts.Contains($target) -or !(Test-Path -LiteralPath $target)) { continue }
        $old = @{}; $current = @{}
        if ($Before.ContainsKey($target)) { $old = $Before[$target] }
        if ($after.ContainsKey($target)) { $current = $after[$target] }
        foreach ($name in @(@($old.Keys) + @($current.Keys) | Sort-Object -Unique)) {
            if ($KeepMimeType -and $name -ceq 'svn:mime-type') { continue }
            if ($old.ContainsKey($name) -and $current.ContainsKey($name) -and $old[$name] -ceq $current[$name]) { continue }
            if (!$old.ContainsKey($name)) {
                [void](Invoke-Svn -Arguments @('propdel', $name, ($target + '@')))
            } else {
                $temp = [IO.Path]::GetTempFileName()
                try {
                    [IO.File]::WriteAllBytes($temp, [Convert]::FromBase64String($old[$name]))
                    [void](Invoke-Svn -Arguments @('propset', $name, '--file', $temp, ($target + '@')))
                } finally { [IO.File]::Delete($temp) }
            }
        }
    }
    if ($KeepMimeType) {
        Write-MergeLog '无属性冲突的路径已保留本次 svn:mime-type 变更，其余属性已恢复至合并前状态。'
        if ($propertyConflicts.Count) { Write-MergeLog '有属性冲突的路径保留 SVN 合并现场，请手动处理。' }
        return
    }
    foreach ($entry in @(Get-SvnStatus $Path)) {
        $state = $entry.'wc-status'
        # Never resolve text/tree conflicts as a side effect of restoring properties.
        if ($state.GetAttribute('props') -eq 'conflicted' -and $state.GetAttribute('item') -ne 'conflicted' -and $state.GetAttribute('tree-conflicted') -ne 'true') {
            [void](Invoke-Svn -Arguments @('resolve', '--accept', 'working', '--depth', 'empty', ($entry.GetAttribute('path') + '@')))
        }
    }
    Write-MergeLog '已恢复合并前的属性状态（包括 svn:mergeinfo），新路径上的属性已移除。'
}

function Get-MergeConflictPaths($Status) {
    foreach ($entry in $Status) {
        $state = $entry.'wc-status'
        if ($state.GetAttribute('item') -eq 'conflicted' -or $state.GetAttribute('props') -eq 'conflicted' -or
            $state.GetAttribute('tree-conflicted') -eq 'true') {
            $entry.GetAttribute('path')
        }
    }
}

function Update-MergeModule($Analysis, [string]$Module, [bool]$ContinueMerge = $false) {
    # Revalidate the selected path and refuse existing conflicts before updating.
    Test-MergeTargets $Analysis @($Module) $true
    $local = Join-Path $Analysis.WorkingCopy $Module.Replace('/', '\')
    Write-MergeLog "正在更新模块：$local"
    Write-MergeLog (Invoke-Svn -Arguments @('update', '--accept', 'postpone', '--ignore-externals', ($local + '@')))
    $conflicts = @(Get-MergeConflictPaths @(Get-SvnStatus $local))
    if ($conflicts.Count) {
        throw "更新产生冲突，请先解决冲突。未自动重试合并。`r`n$($conflicts -join [Environment]::NewLine)"
    }
    if ($ContinueMerge) { Write-MergeLog '模块更新完成，将继续合并前检查。' }
    else { Write-MergeLog '模块更新完成。请核对更新结果，重新分析并仅勾选尚未完成的模块后执行合并。' }
}

function Resume-ModuleMerge($Request, [string]$Module) {
    $pending = @($Request.Analysis.Rows | Where-Object { $_.Path -cin $Request.Selected -and $_.Status -notin @('合并完成', '预演完成') })
    if (!$pending.Count) { throw '没有待继续的模块。' }
    # One update and one reanalysis, followed by checks, execution and the summary.
    $progress = @{ Completed = 0; Total = 2 * $pending.Count + 3 }
    Write-OperationProgress '正在更新模块' $progress.Completed $progress.Total $Module
    Update-MergeModule $Request.Analysis $Module $true
    $progress.Completed++
    $revisions = @($pending | ForEach-Object { $_.Revisions } | Sort-Object -Unique)
    $paths = @($pending | ForEach-Object { $_.Path })
    Write-MergeLog '更新成功，正在重新分析尚未完成的模块…'
    Write-OperationProgress '正在重新分析尚未完成的模块' $progress.Completed $progress.Total
    $fresh = New-MergeAnalysis $Request.Analysis.WorkingCopy $Request.Analysis.Source ($revisions -join ',') $paths $Request.Analysis.Direction
    # Keep the original per-module revision selection; do not expand the request.
    foreach ($row in $fresh.Rows) {
        $original = $pending | Where-Object { $_.Path -ceq $row.Path }
        $row.Revisions = @($row.Revisions | Where-Object { $_ -in $original.Revisions })
    }
    $progress.Completed++
    $result = Invoke-ModuleMerge $fresh $paths $Request.DryRun $true $Request.AllowLocalChanges $Request.PropertyMergeMode -ContinueOnConflict ([bool]$Request['ContinueOnConflict']) -Progress $progress
    foreach ($row in $Request.Analysis.Rows) {
        $updated = @($result.Analysis.Rows | Where-Object { $_.Path -ceq $row.Path })
        if ($updated.Count) { $row.Status = $updated[0].Status }
    }
    $result.Analysis = $Request.Analysis
    return $result
}

function Invoke-ModuleMerge($Analysis, [string[]]$Selected, [bool]$DryRun, [bool]$ExcludeUnmatched, [bool]$AllowLocalChanges = $false, [ValidateSet('MimeOnly', 'None', 'All')][string]$PropertyMergeMode = 'MimeOnly', [bool]$UpdateBeforeMerge = $false, [string]$CommitMessage, [bool]$ContinueOnConflict = $false, $Progress) {
    if (!$Selected.Count) { throw '请至少勾选一个模块。' }
    if ($Analysis.Unmatched.Count -and !$ExcludeUnmatched) { throw '存在未匹配路径，需补充模块或明确排除。' }
    foreach ($row in $Analysis.Rows) { $row.Status = '未执行'; if ($row.Path -cnotin $Selected) { $row.Status = '已排除' } }
    $failure = ''
    $updateModule = ''
    $changedRows = @()
    $conflictPaths = New-Object 'System.Collections.Generic.List[string]'
    $changeCheckFailed = $false
    $shouldUpdate = $UpdateBeforeMerge -and !$DryRun
    if (!$Progress) {
        $modulePasses = if ($shouldUpdate) { 4 } else { 2 }
        $Progress = @{ Completed = 0; Total = $modulePasses * $Selected.Count + 1 }
    }
    $stage = if ($DryRun) { '预演中' } else { '合并中' }
    try {
        if ($DryRun) {
            $propertyModeLabel = $script:PropertyMergeModeLabels[$PropertyMergeMode]
            Write-MergeLog "预演显示 SVN 原始属性变化。正式合并的属性模式为「$propertyModeLabel」。"
        }
        Write-MergeLog '正在检查全部所选模块…'
        Test-MergeTargets $Analysis $Selected $AllowLocalChanges $Progress '正在检查模块'
        if ($shouldUpdate) {
            Write-MergeLog '合并前更新：先更新全部所选模块，全部成功后才开始合并。'
            foreach ($module in $Selected) {
                Write-OperationProgress '正在更新目标模块' $Progress.Completed $Progress.Total $module
                Update-MergeModule $Analysis $module $true
                $Progress.Completed++
            }
            Test-MergeTargets $Analysis $Selected $AllowLocalChanges $Progress '正在复核更新后的目标模块'
        }
        foreach ($row in $Analysis.Rows) {
            if ($row.Path -cnotin $Selected) { continue }
            $row.Status = '执行中'
            Write-OperationProgress $stage $Progress.Completed $Progress.Total $row.Path
            Write-MergeLog "$(if ($DryRun) {'预演'} else {'合并'}) $($row.Path) revision $($row.Revisions -join ',')"
            $args = @('merge', '-c', ($row.Revisions -join ','), '--accept', 'postpone')
            if ($DryRun) { $args += '--dry-run' }
            $local = Join-Path $Analysis.WorkingCopy $row.Path.Replace('/', '\')
            $args += @(((Join-SvnUrl $Analysis.Source $row.Path) + '@'), $local)
            $beforeProperties = $null
            if ($PropertyMergeMode -ne 'All' -and !$DryRun) { $beforeProperties = Get-PropertySnapshot $local }
            $beforeChanges = $null
            if (!$DryRun) {
                try {
                    $properties = $beforeProperties
                    if ($null -eq $properties) { $properties = Get-PropertySnapshot $local }
                    $beforeChanges = Get-MergeChangeSnapshot @(Get-SvnStatus $local) $properties
                } catch { $changeCheckFailed = $true; Write-MergeLog "无法读取 $($row.Path) 的合并前状态：$($_.Exception.Message)" }
            }
            try { $output = Invoke-Svn $args }
            finally {
                if ($null -ne $beforeProperties) {
                    Restore-MergeProperties $local $beforeProperties -KeepMimeType:($PropertyMergeMode -eq 'MimeOnly')
                }
            }
            Write-MergeLog $output
            $status = @()
            if (!$DryRun) { $status = @(Get-SvnStatus $local) }
            $conflicts = @(if ($DryRun) {
                foreach ($match in [regex]::Matches($output, '(?m)^(?:C...|.C..|...C)[ \t]+([^\r\n]+)')) {
                    $match.Groups[1].Value
                }
            } else { Get-MergeConflictPaths $status })
            if ($conflicts.Count) {
                $conflictPaths.AddRange([string[]]$conflicts)
                $row.Status = if ($DryRun) { '预演发现冲突' } else { '有冲突待处理' }
                Write-MergeLog ("$($row.Path)：$($row.Status)" + [Environment]::NewLine + ($conflicts -join [Environment]::NewLine))
                if (!$ContinueOnConflict) { throw "模块 $($row.Path) 存在冲突，已停止后续模块。" }
            } else {
                $row.Status = if ($DryRun) { '预演完成' } else { '合并完成' }
            }
            $afterChanges = $null
            if (!$conflicts.Count -and $null -ne $beforeChanges) {
                try {
                    $afterChanges = Get-MergeChangeSnapshot $status (Get-PropertySnapshot $local)
                    if ($beforeChanges -cne $afterChanges) { $changedRows += $row }
                } catch { $changeCheckFailed = $true; Write-MergeLog "无法核对 $($row.Path) 的合并后状态：$($_.Exception.Message)" }
            }
            if (!$conflicts.Count -and ($DryRun -or $null -ne $afterChanges)) { $Progress.Completed++ }
        }
    } catch {
        $failure = $_.Exception.Message
        # Retrying the batch would preflight targets with newly created conflicts.
        if (($DryRun -or !$conflictPaths.Count) -and $failure -match 'E195020') {
            foreach ($entry in $Analysis.Rows) { if ($entry.Status -eq '执行中') { $updateModule = $entry.Path } }
        }
        foreach ($row in $Analysis.Rows) { if ($row.Status -eq '执行中') { $row.Status = '失败/需检查' } }
        Write-MergeLog $failure
    }
    if (!$failure) { Write-OperationProgress '正在汇总结果' $Progress.Completed $Progress.Total }
    foreach ($row in $Analysis.Rows) { Write-MergeLog "$($row.Path)：$($row.Status)" }
    if ($ExcludeUnmatched) { foreach ($change in $Analysis.Unmatched) { Write-MergeLog "已排除：r$($change.Revision) $($change.Path)" } }
    $historyMessage = ''
    # On failure the user may finish the selected modules manually.
    $historyRows = $changedRows
    if (!$DryRun -and ($failure -or $conflictPaths.Count)) { $historyRows = @($Analysis.Rows | Where-Object { $_.Path -cin $Selected }) }
    if ($historyRows.Count) {
        $historyMessage = New-MergeHistoryMessage $Analysis $historyRows $CommitMessage
        Write-TortoiseMergeHistory $Analysis $historyMessage
    }
    Write-MergeLog '未自动提交或回滚。请检查改动、冲突及 svn:mergeinfo，再使用 TortoiseSVN 统一提交。'
    if (!$failure -and !$conflictPaths.Count -and !$changeCheckFailed) {
        $finishedStage = if ($DryRun) { '预演完成' } else { '合并完成' }
        $Progress.Completed++
        Write-OperationProgress $finishedStage $Progress.Completed $Progress.Total
    }
    [pscustomobject]@{ Analysis = $Analysis; Error = $failure; UpdateModule = $updateModule; ChangedModules = @($changedRows | ForEach-Object { $_.Path }); HistoryMessage = $historyMessage; ChangeCheckFailed = $changeCheckFailed; ConflictPaths = $conflictPaths.ToArray() }
}

$script:LogQueue = $null
$script:ProgressQueue = $null
