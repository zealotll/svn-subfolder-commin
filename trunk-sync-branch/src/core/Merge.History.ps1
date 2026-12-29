function Get-MergeChangeSnapshot([object[]]$Status, [hashtable]$Properties) {
    # A file can change again while its SVN status remains "modified".
    $files = foreach ($entry in $Status | Sort-Object { $_.GetAttribute('path') }) {
        $item = $entry.'wc-status'.GetAttribute('item')
        if ($item -notin @('added', 'deleted', 'modified', 'replaced', 'missing')) { continue }
        $path = $entry.GetAttribute('path')
        $hash = ''
        if ($item -in @('added', 'modified', 'replaced') -and (Test-Path -LiteralPath $path -PathType Leaf)) {
            $hash = (Get-FileHash -LiteralPath $path -ErrorAction Stop).Hash
        }
        [pscustomobject]@{ Path = $path; Item = $item; Hash = $hash }
    }
    $props = foreach ($path in ($Properties.Keys | Sort-Object)) {
        foreach ($name in ($Properties[$path].Keys | Sort-Object)) {
            [pscustomobject]@{ Path = $path; Name = $name; Value = $Properties[$path][$name] }
        }
    }
    ConvertTo-Json -InputObject @{ Files = @($files); Properties = @($props) } -Depth 5 -Compress
}

function New-MergeHistoryMessage($Analysis, [object[]]$Rows, [string]$FallbackMessage) {
    $revisions = @($Rows | ForEach-Object { $_.Revisions } | ForEach-Object { [long]$_ } | Sort-Object -Unique)
    $suffix = '(r' + ($revisions -join ',r') + ')'
    $messagesByRevision = @{}
    try {
        $args = @('log', '--xml', '--with-revprop', 'svn:log')
        foreach ($revision in $revisions) { $args += @('-r', [string]$revision) }
        $args += ($Analysis.Source + '@')
        [xml]$xml = Invoke-Svn -Arguments $args
        foreach ($entry in $xml.SelectNodes('/log/logentry')) {
            $revision = [long]$entry.GetAttribute('revision')
            $message = $entry.CreateNavigator().Evaluate('string(msg)')
            if (![string]::IsNullOrWhiteSpace($message)) {
                $messagesByRevision[$revision] = ($message -replace '\r\n?|\n', "`r`n").TrimEnd("`r", "`n")
            }
        }
    } catch { Write-MergeLog "无法读取原提交说明，将保留版本号。$($_.Exception.Message)" }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $messages = foreach ($revision in $revisions) {
        if ($messagesByRevision.ContainsKey($revision) -and $seen.Add($messagesByRevision[$revision])) {
            $messagesByRevision[$revision]
        }
    }
    if (!$messages -and ![string]::IsNullOrWhiteSpace($FallbackMessage)) {
        $messages = ($FallbackMessage -replace '\r\n?|\n', "`r`n").TrimEnd("`r", "`n")
    }
    if ($messages) { return ($messages -join "`r`n`r`n") + "`r`n" + $suffix }
    return $suffix
}

function Get-TortoiseCommitHistory([string]$Uuid, [string]$RegistryRoot = 'Software\TortoiseSVN') {
    if ($Uuid -notmatch '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') { throw 'SVN 仓库 UUID 无效。' }
    $history = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$RegistryRoot\History\commit$Uuid")
    if (!$history) { return }
    try {
        for ($i = 0; ; $i++) {
            $message = $history.GetValue("logmsgs$i")
            if ($null -eq $message -or $message -eq '') { break }
            if ($message -is [string]) { $message }
        }
    } finally { $history.Dispose() }
}

function Add-TortoiseMergeHistory([string]$Uuid, [string]$Message, [string]$RegistryRoot = 'Software\TortoiseSVN') {
    if ($Uuid -notmatch '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') { throw 'SVN 仓库 UUID 无效。' }
    $mutex = New-Object Threading.Mutex($false, "Local\SvnModuleMergeHistory-$Uuid")
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { throw '等待写入合并说明历史超时。' }
        $userKey = [Microsoft.Win32.Registry]::CurrentUser
        $settings = $userKey.OpenSubKey($RegistryRoot)
        $limit = 25
        if ($settings) {
            try { $limit = [int]$settings.GetValue('MaxHistoryItems', 25) } finally { $settings.Dispose() }
        }
        if ($limit -le 0) { return $false }
        $history = $userKey.CreateSubKey("$RegistryRoot\History\commit$Uuid")
        try {
            $names = @($history.GetValueNames() | Where-Object { $_ -match '^logmsgs[0-9]+$' })
            $entries = New-Object 'System.Collections.Generic.List[string]'
            $entries.Add($Message)
            $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
            [void]$seen.Add($Message)
            for ($i = 0; $entries.Count -lt $limit; $i++) {
                $old = $history.GetValue("logmsgs$i")
                if ($null -eq $old -or $old -eq '') { break }
                if ($seen.Add([string]$old)) { $entries.Add([string]$old) }
            }
            for ($i = 0; $i -lt $entries.Count; $i++) {
                $history.SetValue("logmsgs$i", $entries[$i], [Microsoft.Win32.RegistryValueKind]::String)
            }
            foreach ($name in $names) {
                if ([long]$name.Substring(7) -ge $entries.Count) { $history.DeleteValue($name, $false) }
            }
        } finally { $history.Dispose() }
        return $true
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Write-TortoiseMergeHistory($Analysis, [string]$Message) {
    try {
        if (Add-TortoiseMergeHistory $Analysis.Uuid $message) {
            Write-MergeLog '说明已加入 TortoiseSVN Log History。'
        } else { Write-MergeLog "TortoiseSVN 历史条数设为 0。可复制以下说明：`r`n$message" }
    } catch { Write-MergeLog "保存说明到 TortoiseSVN Log History 失败：$($_.Exception.Message)`r`n可复制以下说明：`r`n$message" }
}
