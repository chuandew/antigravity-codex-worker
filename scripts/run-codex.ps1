[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SpecFile,

    [Parameter(Mandatory = $true)]
    [string]$SummaryFile,

    [string]$MetaFile = "",

    # -Workdir already matches -WorkDir case-insensitively.
    [Alias('Cwd', 'Cd')]
    [string]$WorkDir = (Get-Location).Path,

    [string]$WorktreeDir = "",

    [string]$WorktreeBranch = "",

    [string]$BaseRef = "HEAD",

    [string]$Sandbox = "workspace-write",

    [string]$Model = "",

    [string]$ReasoningEffort = "",

    [switch]$ResumeLast,

    [Alias('SkipGitRepoCheck')]
    [switch]$SkipGitCheck,

    [string[]]$Image = @(),

    [Alias('Timeout')]
    [int]$TimeoutSeconds = 0,

    [string]$RosterFile = ""
)

$ErrorActionPreference = "Stop"
$baseRefExplicit = $PSBoundParameters.ContainsKey("BaseRef")
$branchExplicit = $PSBoundParameters.ContainsKey("WorktreeBranch")
$utf8NoBom = [Text.UTF8Encoding]::new($false)
$windows = [IO.Path]::DirectorySeparatorChar -eq '\'
$mac = -not $windows -and [Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX)
$pathComparison = if ($windows -or $mac) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
$gitCmd = if (-not $SkipGitCheck) { Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 }

function Get-LinkTarget([IO.FileSystemInfo]$Info) {
    if ($Info.Attributes -ne -1 -and ($Info.Attributes -band [IO.FileAttributes]::Directory)) {
        $Info = [IO.DirectoryInfo]::new($Info.FullName)
    }
    if ($Info.PSObject.Properties['LinkTarget']) {
        if (-not [string]::IsNullOrEmpty($Info.LinkTarget)) { return $Info.LinkTarget }
    } elseif ($Info.Attributes -ne -1 -and ($Info.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        # Windows PowerShell exposes LinkType and Target through its FileSystemInfo adapter.
        $link = $Info.LinkType -in 'SymbolicLink', 'Junction'
        if ($link -or -not $PSCmdlet.Stopping) {
            $target = @($Info.Target)[0]
            if ($target) { return $target }
            if ($link) { throw "Cannot resolve link: $($Info.FullName)" }
        }
    }
}

function Get-PhysicalPath([string]$Path, [int]$Depth = 0, [switch]$WorktreeRoot) {
    if ($Depth -gt 40) { throw "Symlink loop or path too deep: $Path" }
    if (-not [IO.Path]::IsPathRooted($Path)) {
        $Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    }
    $full = [IO.Path]::GetFullPath($Path)
    if ([IO.Path]::GetPathRoot($full) -eq $full) { return $full }
    $full = $full.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $parent = [IO.Path]::GetDirectoryName($full)
    $parent = Get-PhysicalPath $parent ($Depth + 1)
    $physical = [IO.Path]::Combine($parent, [IO.Path]::GetFileName($full))
    $target = Get-LinkTarget ([IO.FileInfo]::new($physical))
    if ($target) {
        $target = [IO.Path]::Combine($parent, $target)
        if ($WorktreeRoot -and -not [IO.Directory]::Exists($target)) { throw "Invalid linked worktree directory: $physical" }
        return Get-PhysicalPath $target ($Depth + 1) -WorktreeRoot:$WorktreeRoot
    }
    return $physical
}

function Get-OutputPath([string]$Path) {
    if ($Path.EndsWith('/') -or $Path.EndsWith('\')) { throw "Output path must name a file: $Path" }
    $raw = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $file = [IO.FileInfo]::new($raw)
    if ([IO.Directory]::Exists($raw) -or
        ($file.Attributes -ne -1 -and ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) -or
        (Get-LinkTarget $file)) {
        throw "Invalid output file: $Path"
    }
    return Get-PhysicalPath $raw
}

function Test-InWorktree([string]$Path) {
    $prefix = $WorktreeDir.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    return $Path.Equals($WorktreeDir, $pathComparison) -or $Path.StartsWith($prefix, $pathComparison)
}

# ProcessStartInfo.Arguments uses the native argv quoting convention on .NET Framework.
function Join-NativeArguments([string[]]$Values) {
    $quoted = foreach ($value in $Values) {
        '"' + (($value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    return $quoted -join ' '
}

function Invoke-Git([string]$Dir, [string[]]$GitArgs, [switch]$Probe, [switch]$Binary) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $gitCmd.Source
    $info.WorkingDirectory = $Dir
    $info.Arguments = Join-NativeArguments $GitArgs
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    $buffer = [IO.MemoryStream]::new()
    try {
        $errTask = $process.StandardError.ReadToEndAsync()
        $process.StandardOutput.BaseStream.CopyTo($buffer)
        $process.WaitForExit()
        $errorText = $errTask.GetAwaiter().GetResult()
        $code = $process.ExitCode
        if ($code -ne 0 -and -not $Probe) { throw "git $GitArgs failed ($code): $errorText" }
        if ($Binary) { return [Convert]::ToBase64String($buffer.ToArray()) }
        $output = $utf8NoBom.GetString($buffer.ToArray()).TrimEnd([char]10, [char]13)
        if ($Probe) { return [pscustomobject]@{ Code = $code; Output = $output } }
        return $output
    } finally {
        $buffer.Dispose()
        $process.Dispose()
    }
}

function Get-GitDirectory([string]$Dir, [string]$Option) {
    $path = Invoke-Git $Dir @('rev-parse', $Option)
    return Get-PhysicalPath ([IO.Path]::Combine($Dir, $path))
}

function Test-Repo([string]$Dir) {
    if (-not $gitCmd -or -not [IO.Directory]::Exists($Dir)) { return $false }
    $probe = Invoke-Git $Dir @('rev-parse', '--is-inside-work-tree') -Probe
    return $probe.Code -eq 0 -and $probe.Output -eq 'true'
}

function Assert-UntrackedOutputs([string]$Dir) {
    $root = Get-GitDirectory $Dir '--show-toplevel'
    $prefix = $root.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $ignoreCase = $windows -or (Invoke-Git $Dir @('config', '--bool', 'core.ignorecase') -Probe).Output -eq 'true'
    if ($ignoreCase) { $script:pathComparison = [StringComparison]::OrdinalIgnoreCase }
    foreach ($path in $MetaFile, $SummaryFile, $RosterFile) {
        if (-not $path) { continue }
        if ($path.StartsWith($prefix, $pathComparison)) {
            $relative = $path.Substring($prefix.Length).Replace([IO.Path]::DirectorySeparatorChar, [char]'/')
            $pathspec = if ($ignoreCase) { ":(icase,literal)$relative" } else { ":(literal)$relative" }
            if (Invoke-Git $root @('ls-files', '--', $pathspec)) {
                if ($path.Equals($MetaFile, $pathComparison)) { $script:metaReady = $false }
                if ($path.Equals($RosterFile, $pathComparison)) { $script:RosterFile = '' }
                throw "Output is tracked by Git: $path"
            }
        }
    }
}

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($utf8NoBom.GetBytes($Text))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Get-GitHead([string]$Dir) {
    try {
        $head = Invoke-Git $Dir @('rev-parse', '--verify', '--quiet', 'HEAD^{commit}') -Probe
        if ($head.Code -eq 0) { return $head.Output }
        if ($head.Code -eq 1) {
            $ref = Invoke-Git $Dir @('symbolic-ref', '-q', 'HEAD')
            if ((Invoke-Git $Dir @('show-ref', '--verify', '--quiet', $ref) -Probe).Code -eq 1) { return 'UNBORN' }
        }
    } catch { }
    return ''
}

function Get-GitDirtyCount([string]$Dir) {
    try {
        $status = Invoke-Git $Dir @('status', '--porcelain', '-uall')
        if (-not $status) { return 0 }
        return $status.Split([char]10).Count
    } catch { return $null }
}

function Get-GitStateFingerprint([string]$Dir, [string]$Head) {
    if (-not $Head) { return $null }
    try {
        $root = Get-GitDirectory $Dir '--show-toplevel'
        $ref = Invoke-Git $root @('symbolic-ref', '-q', 'HEAD') -Probe
        if ($ref.Code -notin 0, 1) { return $null }
        $symref = if ($ref.Code -eq 0) { $ref.Output } else { 'DETACHED' }
        $state = [Text.StringBuilder]::new("HEAD=$Head`nSYMREF=$symref`n")
        [void]$state.AppendLine((Invoke-Git $root @('status', '--porcelain', '-uall') -Binary))
        [void]$state.AppendLine('---DIFF---').AppendLine((Invoke-Git $root @('diff', '--no-ext-diff', '--no-textconv', '--binary', '--') -Binary))
        [void]$state.AppendLine('---CACHED---').AppendLine((Invoke-Git $root @('diff', '--cached', '--no-ext-diff', '--no-textconv', '--binary', '--') -Binary))
        [void]$state.AppendLine('---UNTRACKED---')
        $paths = Invoke-Git $root @('ls-files', '--others', '--exclude-standard', '-z')
        foreach ($path in $paths.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            [void]$state.Append($path).Append([char]0)
            $item = [IO.FileInfo]::new([IO.Path]::Combine($root, $path))
            $target = Get-LinkTarget $item
            if ($target) {
                [void]$state.Append('L:').Append($target)
            } elseif ($item.Exists) {
                [void]$state.Append($item.Attributes).Append($item.UnixFileMode).Append(':')
                [void]$state.Append((Invoke-Git $root @('hash-object', '--no-filters', '--', $path)))
            } else {
                [void]$state.Append('MISSING')
            }
            [void]$state.Append([char]0)
        }
        return Get-StringSha256 $state.ToString()
    } catch { return $null }
}

function Get-SummaryStatus([string]$Path) {
    $file = [IO.FileInfo]::new($Path)
    if (-not $file.Exists -or $file.Length -eq 0) { return 'NONE' }
    $reader = [IO.StreamReader]::new($Path, $utf8NoBom)
    try {
        for ($i = 0; $i -lt 15; $i++) {
            $line = $reader.ReadLine()
            if ($null -eq $line) { break }
            if ($line -match '^(?:\s*[-•✓✔]\s+)?[\s#*_`]*STATUS[*_`]*:[\s*_`]*(DONE|BLOCKED)(?:$|[^\p{L}\p{Nd}])') {
                return $Matches[1].ToUpperInvariant()
            }
        }
    } finally { $reader.Dispose() }
    return 'UNKNOWN'
}

# The receipt is a flat object with fixed ASCII keys and scalar values.
function Format-ReceiptJson($Meta) {
    $fields = foreach ($entry in $Meta.GetEnumerator()) {
        $value = $entry.Value
        if ($null -eq $value) { $json = 'null' }
        elseif ($value -is [bool]) { $json = $value.ToString().ToLowerInvariant() }
        elseif ($value -is [string]) {
            $escaped = $value.Replace('\', '\\').Replace('"', '\"').Replace("`t", '\t').Replace("`r", '\r').Replace("`n", '\n')
            $json = '"' + [regex]::Replace($escaped, '[\x00-\x1f]', { param($m) '\u{0:x4}' -f [int][char]$m.Value }) + '"'
        } else { $json = $value.ToString([Globalization.CultureInfo]::InvariantCulture) }
        '  "' + $entry.Key + '": ' + $json
    }
    return "{`n" + ($fields -join ",`n") + "`n}`n"
}

function Publish-TextFile([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $tmp = "$Path.tmp.$PID"
    $published = $false
    $stream = [IO.File]::Open($tmp, [IO.FileMode]::CreateNew)
    try {
        try {
            $bytes = $utf8NoBom.GetBytes($Text)
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
        if ([IO.File].GetMethod('Move', [type[]]@([string], [string], [bool]))) {
            [IO.File]::Move($tmp, $Path, $true)
        } elseif ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($tmp, $Path, [NullString]::Value)
        } else { [IO.File]::Move($tmp, $Path) }
        $published = $true
    } finally {
        if (-not $published) { [IO.File]::Delete($tmp) }
    }
}

function Update-RosterFile([string]$Status, [string]$Summary = '-', [string]$Reason = '',
                           [int]$DurationSec = 0, $Dirty = $gitDirtyBefore) {
    if (-not $RosterFile) { return }
    $rosterKey = if ($windows -or $mac) { $RosterFile.ToUpperInvariant() } else { $RosterFile }
    $name = "codex-worker-roster-$(Get-StringSha256 $rosterKey)"
    if ($windows) { $name = "Global\$name" }
    $held = $false
    $lock = [Threading.Mutex]::new($false, $name)
    try {
        try { $held = $lock.WaitOne(10000) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw "Timed out waiting for roster lock: $RosterFile" }
        if (-not (Get-OutputPath $RosterFile).Equals($RosterFile, $pathComparison)) {
            throw "Roster path changed: $RosterFile"
        }

        $baseName = [IO.Path]::GetFileName($MetaFile)
        $taskKey = $baseName -creplace '[-.]meta\.json\z', ''
        if (-not $taskKey) { $taskKey = $baseName }
        $branch = if ($activeWorktreeBranch) { $activeWorktreeBranch } else { '-' }
        if (-not $Reason) { $Reason = '-' }
        if ($null -eq $Dirty) { $Dirty = '-' }
        $updated = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        $fields = @($taskKey, $branch, $Status, $Summary, $Reason, $DurationSec, $Dirty, $updated, $MetaFile) -replace '[\t\r\n]', ' '
        $row = $fields -join "`t"
        $header = "task`tbranch`tstatus`tsummary_status`tfailure_reason`tduration_sec`tgit_dirty_after`tupdated_at`tmeta_file"
        $content = [Text.StringBuilder]::new()
        [void]$content.Append($header).Append("`n")
        $replaced = $false
        if ([IO.File]::Exists($RosterFile)) {
            foreach ($line in [IO.File]::ReadAllLines($RosterFile, $utf8NoBom)) {
                if ($line.Equals($header)) { continue }
                $columns = $line.Split([char]9)
                if ($columns.Length -ge 9 -and $columns[8].Equals($fields[8])) {
                    if ($replaced) { continue }
                    $line = $row
                    $replaced = $true
                }
                [void]$content.Append($line).Append("`n")
            }
        }
        if (-not $replaced) { [void]$content.Append($row).Append("`n") }
        Publish-TextFile $RosterFile $content.ToString()
    } finally {
        if ($held) { $lock.ReleaseMutex() }
        $lock.Dispose()
    }
}

function Get-FailureReason {
    switch ($runStatus) {
        'completed' { return '' }
        'completed_no_summary' { return 'none_summary' }
        'timed_out' { return 'timeout' }
        'interrupted' { return 'interrupted' }
    }
    if ($wsIdleTripped) { return 'ws_idle_timeout' }
    if (-not $codexStarted) {
        if ($exitCode -eq 127) { return 'codex_not_found' }
        return 'setup_error'
    }
    $stderr = $stderrTail.ToString()
    if ($stderr -match '(^|[^0-9])429([^0-9]|$)|rate[\s_-]*limit|too many requests|quota exceeded|insufficient_quota') { return 'rate_limited' }
    if ($stderr -match 'daybreak|usage policy|safety filter|content_policy|policy violation|flagged by safety') { return 'daybreak_blocked' }
    if ($stderr -match '(^|[^0-9])401([^0-9]|$)|unauthorized|invalid[\s_-]*api[\s_-]*key|authentication failed|not logged in|token expired') { return 'auth_error' }
    if ($stderr -match 'bwrap|bubblewrap|landlock|seccomp|operation not permitted.*sandbox|sandbox.*failed') { return 'sandbox_error' }
    if ($stderr -match 'idle timeout waiting for websocket|stream disconnected|stream_idle_timeout') { return 'ws_idle_timeout' }
    if ($stderr -match 'econnrefused|econnreset|etimedout|connection refused|network error|tls handshake|502 bad gateway|503 service unavailable|504 gateway') { return 'network_error' }
    return 'nonzero_exit'
}

function Drain-Stderr([switch]$Final) {
    # Only the launcher touches the tail. Fixed-size reads also stream unterminated lines.
    # Bound each turn for timeout checks, and the final wait for inherited pipe handles.
    $budgetMs = if ($Final) { 500 } else { 50 }
    $deadline = $runTimer.ElapsedMilliseconds + $budgetMs
    while ($null -ne $errTask) {
        $remainingMs = $deadline - $runTimer.ElapsedMilliseconds
        if ($remainingMs -le 0) { break }
        if (-not $errTask.IsCompleted -and (-not $Final -or -not $errTask.Wait([int]$remainingMs))) { break }
        $count = $errTask.GetAwaiter().GetResult()
        $script:errTask = $null
        if ($count -eq 0) { break }
        [Console]::Error.Write($errBuffer, 0, $count)
        [void]$stderrTail.Append($errBuffer, 0, $count)
        if ($stderrTail.Length -gt 65536) { [void]$stderrTail.Remove(0, $stderrTail.Length - 65536) }
        $script:errTask = $errReader.ReadAsync($errBuffer, 0, $errBuffer.Length)
    }
}

function Stop-CodexProcess([Diagnostics.Process]$Process) {
    if ($Process.HasExited) { return }
    try {
        if ($Process.GetType().GetMethod('Kill', [type[]]@([bool]))) { $Process.Kill($true) }
        else {
            if ($windows) {
                $killInfo = [Diagnostics.ProcessStartInfo]::new([IO.Path]::Combine($env:SystemRoot, 'System32', 'taskkill.exe'), "/T /F /PID $($Process.Id)")
                $killInfo.UseShellExecute = $false
                $killInfo.CreateNoWindow = $true
                $killer = [Diagnostics.Process]::Start($killInfo)
                try { [void]$killer.WaitForExit(5000) } finally { $killer.Dispose() }
            }
            if (-not $Process.HasExited) { $Process.Kill() }
        }
    } catch {
        if (-not $Process.HasExited) { throw }
    }
    if (-not $Process.WaitForExit(5000)) { throw "Process $($Process.Id) did not terminate" }
}

function Assert-Base([string]$Dir, [string]$Ref) {
    if ($baseRefExplicit) {
        $base = Invoke-Git $SourceWorkDir @('rev-parse', '--verify', '--end-of-options', "${BaseRef}^{commit}")
        $tip = Invoke-Git $Dir @('rev-parse', '--verify', "${Ref}^{commit}")
        if ($base -cne $tip) { throw "$Ref does not match explicit -BaseRef $BaseRef" }
    }
}

function Open-WriteLock([string]$Path) {
    # Setup mutex serializes stale-owner recovery. The live handle denies deletion.
    if ([IO.File]::Exists($Path)) {
        try {
            # DeleteOnClose also requests delete access on the writer's handle.
            $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
            $inputFile = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
            try {
                $reader = [IO.StreamReader]::new($inputFile, $utf8NoBom)
                try { $owner = $reader.ReadToEnd().Trim() } finally { $reader.Dispose() }
            } finally { $inputFile.Dispose() }
        } catch [IO.FileNotFoundException] {
            # A live writer may have closed (and deleted) the file since Exists.
            $owner = $null
        } catch [IO.IOException], [UnauthorizedAccessException] { throw "Write worker lock is busy: $Path" }
        if ($null -ne $owner -and ($owner -notmatch '^[1-9][0-9]*$' -or (Get-Process -Id $owner -ErrorAction SilentlyContinue))) {
            throw "Write worker lock is busy: $Path"
        }
        [IO.File]::Delete($Path)
    }
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write,
        [IO.FileShare]::Read, 4096, [IO.FileOptions]::DeleteOnClose)
    try {
        $bytes = $utf8NoBom.GetBytes("$PID`n")
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        return $stream
    } catch { $stream.Dispose(); throw }
}

$execWorkDir = $null
$worktreeCreated = $false
$addingWorktree = $false
$branchCreated = $false
$activeWorktreeBranch = ''
$codexStarted = $false
$codexPid = $null
$mutexHeld = $false
$mutex = $null
$writeLock = $null
$proc = $null
$timedOut = $false
$wsIdleLimit = 2
$wsIdleTripped = $false
$inputStream = $null
$errReader = $null
$errTask = $null
$errBuffer = [char[]]::new(4096)
$stderrTail = [Text.StringBuilder]::new()
$metaReady = $false
$startedUtc = [DateTimeOffset]::UtcNow
$gitHeadBefore = ''
$gitDirtyBefore = $null
$gitFpBefore = $null
$exitCode = 130
$runStatus = 'interrupted'
try {
    if ($TimeoutSeconds -lt 0) { throw "Invalid timeout: $TimeoutSeconds" }
    if ($env:CODEX_MAX_WS_IDLE_RETRIES) {
        if ($env:CODEX_MAX_WS_IDLE_RETRIES -notmatch '^[0-9]+\z') {
            throw "Invalid CODEX_MAX_WS_IDLE_RETRIES: $env:CODEX_MAX_WS_IDLE_RETRIES"
        }
        $digits = $env:CODEX_MAX_WS_IDLE_RETRIES.TrimStart('0')
        $wsIdleLimit = if (-not $digits) { 0 } elseif ($digits.Length -gt 18) { [long]::MaxValue } else { [long]$digits }
    }
    if ($Sandbox -cnotin 'read-only', 'workspace-write', 'danger-full-access') { throw "Invalid sandbox: $Sandbox" }
    if ($ReasoningEffort -cnotin '', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra') { throw "Invalid reasoning effort: $ReasoningEffort" }
    if ($WorktreeDir -and $SkipGitCheck) { throw '-WorktreeDir conflicts with -SkipGitCheck' }
    if (-not $WorktreeDir -and ($baseRefExplicit -or $branchExplicit)) { throw '-WorktreeBranch and -BaseRef require -WorktreeDir' }
    $SourceWorkDir = Get-PhysicalPath $WorkDir
    $ExecWorkDir = $SourceWorkDir
    if (-not [IO.Directory]::Exists($SourceWorkDir)) { throw "Invalid work directory: $WorkDir" }
    $SpecFile = Get-PhysicalPath $SpecFile
    if (-not [IO.File]::Exists($SpecFile)) { throw "Missing spec file: $SpecFile" }
    $specContent = [IO.File]::ReadAllText($SpecFile, $utf8NoBom)
    if (-not $specContent.Length) { throw "Empty spec file: $SpecFile" }
    $images = foreach ($img in $Image) {
        if (-not (Test-Path -LiteralPath $img -PathType Leaf)) { throw "Missing image: $img" }
        Get-PhysicalPath $img
    }

    if (-not $MetaFile) {
        $MetaFile = if ($SummaryFile.EndsWith('-summary.md')) { $SummaryFile.Substring(0, $SummaryFile.Length - 11) + '-meta.json' } else { "$SummaryFile.meta.json" }
    }
    $SummaryFile = Get-OutputPath $SummaryFile
    $MetaFile = Get-OutputPath $MetaFile
    if ($RosterFile) { $RosterFile = Get-OutputPath $RosterFile }
    $gitCommonDir = $null
    if (-not $SkipGitCheck -and (Test-Repo $SourceWorkDir)) {
        $gitCommonDir = Get-GitDirectory $SourceWorkDir '--git-common-dir'
        Assert-UntrackedOutputs $SourceWorkDir
    }
    if ($WorktreeDir) {
        if (-not $gitCommonDir) { throw '-WorktreeDir requires a Git repository' }
        $WorktreeDir = Get-PhysicalPath $WorktreeDir -WorktreeRoot
        if (Test-Repo $WorktreeDir) { Assert-UntrackedOutputs $WorktreeDir }
        foreach ($path in $MetaFile, $SummaryFile, $RosterFile) {
            if (-not $path) { continue }
            if (Test-InWorktree $path) { throw "Output is inside the worktree: $path" }
        }
    }
    if ($SummaryFile.Equals($SpecFile, $pathComparison) -or $MetaFile.Equals($SpecFile, $pathComparison) -or $MetaFile.Equals($SummaryFile, $pathComparison)) {
        throw 'Spec, summary and meta must be distinct files'
    }
    if ($RosterFile -and ($RosterFile.Equals($SpecFile, $pathComparison) -or
        $RosterFile.Equals($SummaryFile, $pathComparison) -or $RosterFile.Equals($MetaFile, $pathComparison))) {
        throw 'Roster must be distinct from spec, summary and meta files'
    }
    if ([IO.File]::Exists($MetaFile)) { [IO.File]::Delete($MetaFile) }
    $metaReady = $true
    if ([IO.File]::Exists($SummaryFile)) { [IO.File]::Delete($SummaryFile) }

    $cmd = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $codexExe = $cmd.Source
    if (-not $codexExe) {
        $candidates = if ($windows) {
            if ($env:LOCALAPPDATA) { [IO.Path]::Combine($env:LOCALAPPDATA, 'Programs\OpenAI\Codex\bin\codex.exe') }
            [IO.Path]::Combine([string[]]@($HOME, '.codex', 'packages', 'standalone', 'current', 'bin', 'codex.exe'))
            if ($env:APPDATA) { [IO.Path]::Combine($env:APPDATA, 'npm', 'codex.cmd') }
        } else {
            [IO.Path]::Combine([string[]]@($HOME, '.local', 'bin', 'codex'))
            [IO.Path]::Combine([string[]]@($HOME, '.codex', 'packages', 'standalone', 'current', 'bin', 'codex'))
        }
        $codexExe = $candidates | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
    }
    if (-not $codexExe) { $exitCode = 127; throw 'Could not locate codex executable' }
    if ($gitCommonDir) {
        $key = if ($windows) { $gitCommonDir.ToUpperInvariant() } else { $gitCommonDir }
        $name = "codex-worker-setup-$(Get-StringSha256 $key)"
        if ($windows) { $name = "Global\$name" }
        $mutex = [Threading.Mutex]::new($false, $name)
        try { $mutexHeld = $mutex.WaitOne(20000) } catch [Threading.AbandonedMutexException] { $mutexHeld = $true }
        if (-not $mutexHeld) { throw "Timed out waiting for setup lock: $gitCommonDir" }
    }
    if ($WorktreeDir) {
        if ($WorktreeDir.Equals($SourceWorkDir, $pathComparison)) { throw 'Worktree is the source directory' }
        if (Test-Path -LiteralPath $WorktreeDir) {
            if (-not (Test-Path -LiteralPath (Join-Path $WorktreeDir '.git') -PathType Leaf)) { throw "Expected a linked Git worktree: $WorktreeDir" }
            $common = Get-GitDirectory $WorktreeDir '--git-common-dir'
            if (-not $common.Equals($gitCommonDir, $pathComparison)) { throw "Worktree belongs to another repository: $WorktreeDir" }
            $admin = Get-GitDirectory $WorktreeDir '--git-dir'
            $backlink = [IO.File]::ReadAllText([IO.Path]::Combine($admin, 'gitdir')).TrimEnd([char]10, [char]13)
            $registered = Get-PhysicalPath ([IO.Path]::Combine($admin, $backlink))
            if (-not $registered.Equals([IO.Path]::Combine($WorktreeDir, '.git'), $pathComparison)) {
                throw "Worktree registration points elsewhere: $WorktreeDir"
            }
            $activeWorktreeBranch = Invoke-Git $WorktreeDir @('branch', '--show-current')
            if ($WorktreeBranch -and $WorktreeBranch -cne $activeWorktreeBranch) { throw "Unexpected worktree branch: $activeWorktreeBranch" }
            Assert-Base $WorktreeDir 'HEAD'
        } else {
            if (-not $WorktreeBranch) { throw '-WorktreeBranch is required to create a worktree' }
            if ((Invoke-Git $SourceWorkDir @('check-ref-format', '--branch', $WorktreeBranch)) -cne $WorktreeBranch) { throw "Invalid branch: $WorktreeBranch" }
            [void](Invoke-Git $SourceWorkDir @('rev-parse', '--verify', 'HEAD^{commit}'))
            if (Get-GitDirtyCount $SourceWorkDir) { Write-Warning 'Uncommitted changes in source will be absent in the new worktree' }
            $ref = "refs/heads/$WorktreeBranch"
            $probe = Invoke-Git $SourceWorkDir @('show-ref', '--verify', '--quiet', $ref) -Probe
            $newBranch = $probe.Code -eq 1
            if ($probe.Code -eq 0) {
                Assert-Base $SourceWorkDir $ref
                $addArgs = @('worktree', 'add', '--', $WorktreeDir, $WorktreeBranch)
            } elseif ($probe.Code -eq 1) {
                $addArgs = @('worktree', 'add', '-b', $WorktreeBranch, '--', $WorktreeDir, $BaseRef)
            } else { throw "Cannot check branch: $ref" }
            $addingWorktree = $true
            [void](Invoke-Git $SourceWorkDir $addArgs)
            $branchCreated = $newBranch
            $worktreeCreated = $true
            $addingWorktree = $false
            $activeWorktreeBranch = $WorktreeBranch
        }
        $ExecWorkDir = $WorktreeDir
        foreach ($path in $MetaFile, $SummaryFile, $RosterFile) {
            if (-not $path) { continue }
            try {
                if (-not (Get-OutputPath $path).Equals($path, $pathComparison)) {
                    throw "Checkout changed output path: $path"
                }
            } catch {
                if ($path.Equals($MetaFile, $pathComparison)) { $metaReady = $false }
                if ($path.Equals($RosterFile, $pathComparison)) { $RosterFile = '' }
                throw
            }
        }
        Assert-UntrackedOutputs $ExecWorkDir
    }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($MetaFile))
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($SummaryFile))
    if ($gitCommonDir) {
        $exclude = Join-Path $gitCommonDir 'info/exclude'
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($exclude))
        if (-not [IO.File]::Exists($exclude) -or [IO.File]::ReadAllLines($exclude) -cnotcontains '.codex-tasks/') {
            [IO.File]::AppendAllText($exclude, "`n# Antigravity codex-worker task artifacts`n.codex-tasks/`n", $utf8NoBom)
        }
        if ($Sandbox -ne 'read-only') {
            $gitDir = Get-GitDirectory $ExecWorkDir '--git-dir'
            $writeLock = Open-WriteLock (Join-Path $gitDir 'codex-worker-write.lock')
        }
        $mutex.ReleaseMutex()
        $mutexHeld = $false
    }

    $codexArgs = @('exec', '--cd', $ExecWorkDir, '--sandbox', $Sandbox, '--color', 'never')
    if ($ResumeLast) { $codexArgs += @('resume', '--last') }
    $codexArgs += @('-c', 'approval_policy="never"')
    if ($SkipGitCheck) { $codexArgs += '--skip-git-repo-check' }
    if ($Model) { $codexArgs += @('--model', $Model) }
    if ($ReasoningEffort) { $codexArgs += @('-c', "model_reasoning_effort=`"$ReasoningEffort`"") }
    foreach ($img in $images) { $codexArgs += @('--image', $img) }
    $codexArgs += @('--output-last-message', $SummaryFile, '-')

    if (-not $SkipGitCheck) {
        $gitHeadBefore = Get-GitHead $ExecWorkDir
        $gitDirtyBefore = Get-GitDirtyCount $ExecWorkDir
        $gitFpBefore = Get-GitStateFingerprint $ExecWorkDir $gitHeadBefore
    }
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.WorkingDirectory = $ExecWorkDir
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardError = $true
    $info.StandardErrorEncoding = $utf8NoBom
    if ($info.PSObject.Properties['StandardInputEncoding']) { $info.StandardInputEncoding = $utf8NoBom }
    $info.FileName = $codexExe
    $info.Arguments = Join-NativeArguments $codexArgs
    if ($windows -and [IO.Path]::GetExtension($codexExe) -in '.cmd', '.bat') {
        if ($codexExe.Contains('!') -or ($codexArgs -like '*!*')) { throw "Paths or arguments containing '!' require a native Codex executable" }
        $info.FileName = $env:ComSpec
        # Expand argument values after cmd has parsed redirections and metacharacters.
        $refs = for ($i = 0; $i -lt $codexArgs.Count; $i++) {
            $info.EnvironmentVariables["CW_ARG_$i"] = Join-NativeArguments @($codexArgs[$i])
            "!CW_ARG_$i!"
        }
        $info.EnvironmentVariables['CW_SHIM'] = '"' + $codexExe + '"'
        $info.Arguments = '/d /v:on /s /c "!CW_SHIM! ' + ($refs -join ' ') + '"'
    }
    $stdinContent = $specContent
    if ($Sandbox -ne 'read-only' -and $env:CODEX_TASTE_RULES_DISABLE -ne '1' -and -not $stdinContent.Contains('<!-- code-taste-rules:start -->')) {
        $tasteRuleFile = if ($env:CODEX_TASTE_RULE_FILE) { $env:CODEX_TASTE_RULE_FILE } else { '' }
        if (-not $tasteRuleFile) {
            $cfgFile = if ($env:CODEX_WORKER_CONFIG) { $env:CODEX_WORKER_CONFIG } elseif ($env:XDG_CONFIG_HOME) { Join-Path $env:XDG_CONFIG_HOME 'codex-worker/env' } elseif ($HOME) { Join-Path $HOME '.config/codex-worker/env' } else { '' }
            if ($cfgFile -and [IO.File]::Exists($cfgFile)) {
                foreach ($cfgLine in [IO.File]::ReadAllLines($cfgFile, $utf8NoBom)) {
                    if ($cfgLine -match '^\s*(?:export\s+)?CODEX_TASTE_RULE_FILE=(.*)$') {
                        $val = $Matches[1].Trim()
                        if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) { $val = $val.Substring(1, $val.Length - 2) }
                        if ($HOME) { $val = $val -replace '^(?:~|\$HOME|\$\{HOME\})/', "$HOME/" }
                        $tasteRuleFile = $val
                        break
                    }
                }
            }
        }
        if ($tasteRuleFile -and [IO.File]::Exists($tasteRuleFile)) {
            $rawRules = [IO.File]::ReadAllText($tasteRuleFile, $utf8NoBom)
            $startMark = '<!-- code-taste-rules:start -->'
            $endMark = '<!-- code-taste-rules:end -->'
            $si = $rawRules.IndexOf($startMark, [StringComparison]::Ordinal)
            $ei = $rawRules.IndexOf($endMark, [StringComparison]::Ordinal)
            $excerpt = if ($si -ge 0 -and $ei -gt $si) { $rawRules.Substring($si + $startMark.Length, $ei - $si - $startMark.Length).Trim() } else { $rawRules.Trim() }
            if ($excerpt) {
                $stdinContent += "`n`n---`n[Systems Code Taste & Concurrency Gates (SSOT)]`n$startMark`n$excerpt`n$endMark`n"
                Write-Host "[CODEX-WORKER] Note    : appended code-taste rules from $tasteRuleFile to stdin (spec unchanged)"
            }
        }
    }
    if ($stdinContent -notmatch '(?i)STATUS:\s*DONE') {
        $stdinContent += "`n`n---`n[Codex Worker Output Contract]`nBegin your final response with a single status line: strictly ``STATUS: DONE`` or ``STATUS: BLOCKED`` (no leading prefix or ✓).`n"
        Write-Host "[CODEX-WORKER] Note    : appended STATUS: DONE | BLOCKED contract to stdin (spec unchanged)"
    }
    $bytes = $utf8NoBom.GetBytes($stdinContent)
    Write-Host "[CODEX-WORKER] Starting $codexExe in $ExecWorkDir ($Sandbox)"
    $proc = [Diagnostics.Process]::Start($info)
    $runTimer = [Diagnostics.Stopwatch]::StartNew()
    $codexPid = $proc.Id
    $codexStarted = $true
    $errReader = $proc.StandardError
    $errTask = $errReader.ReadAsync($errBuffer, 0, $errBuffer.Length)
    try { Update-RosterFile 'running' }
    catch { [Console]::Error.WriteLine("[CODEX-WORKER] Warning: cannot update roster $RosterFile ($($_.Exception.Message))") }

    $inputStream = $proc.StandardInput.BaseStream
    $write = $inputStream.WriteAsync($bytes, 0, $bytes.Length)
    # Pump stderr during both stdin delivery and execution. Either pipe can fill first.
    while (-not $proc.HasExited) {
        $previousRead = $errTask
        Drain-Stderr
        if ($TimeoutSeconds -gt 0 -and $runTimer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
            $timedOut = $true
            Stop-CodexProcess $proc
            break
        }
        # Drain-Stderr replaces the read task on progress, even when the tail is full.
        if ($wsIdleLimit -gt 0 -and $previousRead -ne $errTask) {
            $wsHits = [regex]::Matches($stderrTail.ToString(), '(?im)^(Reconnecting\.\.\.|ERROR:)[^\r\n]*(idle timeout waiting for websocket|stream_idle_timeout)').Count
            if ($wsHits -ge $wsIdleLimit) {
                $wsIdleTripped = $true
                [Console]::Error.WriteLine("[CODEX-WORKER] Early-stop: detected $wsHits WebSocket idle timeout reconnects (limit $wsIdleLimit); preserving worktree for --resume-last --reasoning-effort medium")
                Stop-CodexProcess $proc
                break
            }
        }
        if ($write -and $write.IsCompleted) {
            $write.GetAwaiter().GetResult()
            $inputStream.Close()
            $inputStream = $null
            $write = $null
        }
        $pollMs = if ($write) { 50 } else { 200 }
        if ($errTask) { [void]$errTask.Wait($pollMs) }
        else { [void]$proc.WaitForExit($pollMs) }
    }
    if (-not $timedOut -and -not $wsIdleTripped) {
        $exitCode = $proc.ExitCode
        $runStatus = if ($exitCode -ne 0) { 'failed' } elseif ((Get-SummaryStatus $SummaryFile) -eq 'NONE') { 'completed_no_summary' } else { 'completed' }
    }
} catch [System.Management.Automation.PipelineStoppedException] {
    $runStatus = 'interrupted'
    $exitCode = 130
} catch {
    [Console]::Error.WriteLine("[CODEX-WORKER] $($_.Exception.Message)")
    $runStatus = 'failed'
    if ($codexStarted -and -not $timedOut -and -not $wsIdleTripped) {
        # A broken stdin pipe can precede the child's diagnostic and real exit code.
        $deadline = $runTimer.ElapsedMilliseconds + 1000
        while (-not $proc.HasExited -and $runTimer.ElapsedMilliseconds -lt $deadline) {
            if ($errTask -and -not $errTask.IsFaulted) { try { Drain-Stderr } catch { } }
            [void]$proc.WaitForExit(20)
        }
        $exitCode = if ($proc.HasExited -and $proc.ExitCode -ne 0) { $proc.ExitCode } else { 1 }
    } elseif ($exitCode -ne 127) { $exitCode = 2 }
} finally {
    try {
        if ($timedOut) {
            $exitCode = 124
            $runStatus = 'timed_out'
        } elseif ($wsIdleTripped) {
            $exitCode = 124
            $runStatus = 'failed'
        }
        if ($proc) {
            try { Stop-CodexProcess $proc }
            catch { [Console]::Error.WriteLine("[CODEX-WORKER] Process cleanup failed: $($_.Exception.Message)") }
            try { Drain-Stderr -Final }
            catch { [Console]::Error.WriteLine("[CODEX-WORKER] Stderr capture failed: $($_.Exception.Message)") }
            finally {
                if ($errReader) { $errReader.Dispose() }
                if ($inputStream) { $inputStream.Dispose() }
                $proc.Dispose()
            }
        }
        if (-not $codexStarted) {
            if ($writeLock) { $writeLock.Dispose(); $writeLock = $null }
            try {
                # A failed checkout hook or interruption can leave the branch and registration.
                if ($addingWorktree) {
                    if ([IO.File]::Exists([IO.Path]::Combine($WorktreeDir, '.git'))) {
                        $worktreeCreated = (Get-GitDirectory $WorktreeDir '--git-common-dir').Equals($gitCommonDir, $pathComparison)
                    }
                    $branchCreated = $newBranch -and (Invoke-Git $SourceWorkDir @('show-ref', '--verify', '--quiet', $ref) -Probe).Code -eq 0
                }
                if ($worktreeCreated) { [void](Invoke-Git $SourceWorkDir @('worktree', 'remove', '--force', $WorktreeDir)) }
                if ($branchCreated) { [void](Invoke-Git $SourceWorkDir @('branch', '-D', '--', $WorktreeBranch)) }
            } catch { [Console]::Error.WriteLine("Worktree rollback failed: $($_.Exception.Message)") }
            if ($metaReady -and $WorktreeDir -and (Test-InWorktree $MetaFile)) { $metaReady = $false }
        }
        if ($metaReady) {
            $finishedUtc = [DateTimeOffset]::UtcNow
            $summaryStatus = Get-SummaryStatus $SummaryFile
            $gitHeadAfter = ''
            $gitDirtyAfter = $null
            $gitFpAfter = $null
            if (-not $SkipGitCheck) {
                $gitHeadAfter = Get-GitHead $ExecWorkDir
                $gitDirtyAfter = Get-GitDirtyCount $ExecWorkDir
                $gitFpAfter = Get-GitStateFingerprint $ExecWorkDir $gitHeadAfter
            }
            $failureReason = Get-FailureReason
            $meta = [ordered]@{
                status = $runStatus
                exit_code = $exitCode
                timeout_sec = $TimeoutSeconds
                failure_reason = $failureReason
                launcher_pid = $PID
                codex_pid = $codexPid
                started_at = $startedUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
                finished_at = $finishedUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
                duration_sec = [int][Math]::Max(0, [Math]::Floor(($finishedUtc - $startedUtc).TotalSeconds))
                work_dir = $ExecWorkDir
                source_work_dir = $SourceWorkDir
                worktree_mode = [bool]$WorktreeDir
                worktree_created = $worktreeCreated
                worktree_branch = $activeWorktreeBranch
                sandbox = $Sandbox
                model = $Model
                reasoning_effort = $ReasoningEffort
                resume_last = [bool]$ResumeLast
                spec_file = $SpecFile
                summary_file = $SummaryFile
                summary_present = $summaryStatus -ne 'NONE'
                summary_status = $summaryStatus
                git_dirty_before = $gitDirtyBefore
                git_dirty_after = $gitDirtyAfter
                git_head_before = $gitHeadBefore
                git_head_after = $gitHeadAfter
                git_state_changed = if ($gitFpBefore -and $gitFpAfter) { $gitFpBefore -cne $gitFpAfter } else { $null }
            }
            Publish-TextFile $MetaFile (Format-ReceiptJson $meta)
            # Setup failures can still hold the repository mutex. Never nest it with the roster mutex.
            if ($mutexHeld) {
                $mutex.ReleaseMutex()
                $mutexHeld = $false
            }
            try { Update-RosterFile $runStatus $summaryStatus $failureReason $meta.duration_sec $gitDirtyAfter }
            catch { [Console]::Error.WriteLine("[CODEX-WORKER] Warning: cannot update roster $RosterFile ($($_.Exception.Message))") }
        }
    } finally {
        if ($writeLock) { $writeLock.Dispose() }
        if ($mutexHeld) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
    }
}
$receiptMessage = if ($metaReady) { ". Receipt: $MetaFile" } else { '' }
Write-Host "[CODEX-WORKER] $runStatus (exit $exitCode)$receiptMessage"
exit $exitCode
