[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SpecFile,

    [Parameter(Mandatory = $true)]
    [string]$SummaryFile,

    [string]$MetaFile = "",

    [string]$WorkDir = (Get-Location).Path,

    [string]$WorktreeDir = "",

    [string]$WorktreeBranch = "",

    [string]$BaseRef = "HEAD",

    [ValidateSet("read-only", "workspace-write", "danger-full-access")]
    [string]$Sandbox = "workspace-write",

    [string]$Model = "",

    [ValidateSet("", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")]
    [string]$ReasoningEffort = "",

    [switch]$ResumeLast,

    [switch]$SkipGitCheck,

    [string[]]$Image = @()
)

$ErrorActionPreference = "Stop"

# Ensure clean UTF-8 (no BOM) for both stdin piping to native binaries and console output
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = $utf8NoBom
[Console]::InputEncoding  = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom

function Write-Err([string]$Message) {
    [Console]::Error.WriteLine($Message)
}

if ($WorktreeDir -and $SkipGitCheck) {
    Write-Err "[CODEX-WORKER] -WorktreeDir cannot be combined with -SkipGitCheck."
    exit 2
}

# 1. Resolve Codex CLI executable
$codexExe = $null
$cmd = Get-Command codex -ErrorAction SilentlyContinue
if ($cmd) {
    $codexExe = $cmd.Source
}
if (-not $codexExe) {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\OpenAI\Codex\bin\codex.exe"),
        (Join-Path $HOME ".codex\packages\standalone\current\bin\codex.exe"),
        (Join-Path $env:APPDATA "npm\codex.cmd")
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            $codexExe = $candidate
            break
        }
    }
}
if (-not $codexExe) {
    Write-Err "[CODEX-WORKER] Could not locate codex executable. Ensure OpenAI Codex CLI is installed."
    exit 127
}

# 2. Validate source paths
$SourceWorkDir = [System.IO.Path]::GetFullPath($WorkDir)
$SpecFile      = [System.IO.Path]::GetFullPath($SpecFile)

if (-not (Test-Path -LiteralPath $SourceWorkDir -PathType Container)) {
    Write-Err "[CODEX-WORKER] WorkDir does not exist: $SourceWorkDir"
    exit 2
}
if (-not (Test-Path -LiteralPath $SpecFile -PathType Leaf)) {
    Write-Err "[CODEX-WORKER] SpecFile does not exist: $SpecFile"
    exit 2
}

$specContent = Get-Content -LiteralPath $SpecFile -Raw -Encoding UTF8
if ([string]::IsNullOrWhiteSpace($specContent)) {
    Write-Err "[CODEX-WORKER] SpecFile is empty: $SpecFile"
    exit 2
}

$gitCmd = Get-Command git -ErrorAction SilentlyContinue

function Invoke-GitQuiet([string]$Dir, [string[]]$GitArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & $gitCmd.Source -C $Dir @GitArgs 2>$null
        return [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Output   = $out
        }
    }
    finally {
        $ErrorActionPreference = $prev
    }
}

# 3. Optional isolated Git worktree setup
$ExecWorkDir          = $SourceWorkDir
$worktreeMode         = $false
$worktreeCreated      = $false
$activeWorktreeBranch = ""
$codexStarted         = $false

if ($WorktreeDir) {
    if (-not $gitCmd) {
        Write-Err "[CODEX-WORKER] git is required for -WorktreeDir."
        exit 2
    }
    if ((Invoke-GitQuiet $SourceWorkDir @("rev-parse", "--is-inside-work-tree")).ExitCode -ne 0) {
        Write-Err "[CODEX-WORKER] -WorkDir is not a Git repository: $SourceWorkDir"
        exit 2
    }
    if ((Invoke-GitQuiet $SourceWorkDir @("rev-parse", "--verify", "HEAD")).ExitCode -ne 0) {
        Write-Err "[CODEX-WORKER] Repository has no commits yet; create an initial commit before using -WorktreeDir."
        exit 2
    }

    $WorktreeDir = [System.IO.Path]::GetFullPath($WorktreeDir)
    $wtParent = Split-Path -Parent $WorktreeDir
    if ($wtParent -and -not (Test-Path -LiteralPath $wtParent)) {
        New-Item -ItemType Directory -Path $wtParent -Force | Out-Null
    }
    $worktreeMode = $true

    if (Test-Path -LiteralPath $WorktreeDir) {
        $dotGitPath = Join-Path $WorktreeDir ".git"
        $isValidWt = (Test-Path -LiteralPath $WorktreeDir -PathType Container) -and (Test-Path -LiteralPath $dotGitPath)
        if ($isValidWt) {
            $isValidWt = ((Invoke-GitQuiet $WorktreeDir @("rev-parse", "--is-inside-work-tree")).ExitCode -eq 0)
        }
        if (-not $isValidWt) {
            Write-Err "[CODEX-WORKER] Existing -WorktreeDir is not a valid Git worktree: $WorktreeDir"
            exit 2
        }
        $existingBranch = ((Invoke-GitQuiet $WorktreeDir @("branch", "--show-current")).Output | Out-String).Trim()
        if ($WorktreeBranch -and ($existingBranch -ne $WorktreeBranch)) {
            $shownBranch = if ($existingBranch) { $existingBranch } else { "(detached)" }
            Write-Err "[CODEX-WORKER] Existing worktree is on branch '$shownBranch', expected '$WorktreeBranch': $WorktreeDir"
            exit 2
        }
        $activeWorktreeBranch = if ($existingBranch) { $existingBranch } else { $WorktreeBranch }
    } else {
        if (-not $WorktreeBranch) {
            Write-Err "[CODEX-WORKER] -WorktreeBranch is required when creating a new -WorktreeDir."
            exit 2
        }
        $srcDirtyProbe = Invoke-GitQuiet $SourceWorkDir @("status", "--porcelain")
        $srcDirtyCount = @($srcDirtyProbe.Output | Where-Object { $_ -ne "" }).Count
        if ($srcDirtyCount -gt 0) {
            Write-Err "[CODEX-WORKER] Warning: source repo has $srcDirtyCount uncommitted change(s); new worktree checks out committed ref without them."
        }
        if ((Invoke-GitQuiet $SourceWorkDir @("show-ref", "--verify", "--quiet", "refs/heads/$WorktreeBranch")).ExitCode -eq 0) {
            & $gitCmd.Source -C $SourceWorkDir worktree add $WorktreeDir $WorktreeBranch
        } else {
            & $gitCmd.Source -C $SourceWorkDir worktree add -b $WorktreeBranch $WorktreeDir $BaseRef
        }
        if ($LASTEXITCODE -ne 0) {
            $wtExit = $LASTEXITCODE
            Write-Err "[CODEX-WORKER] Failed to create git worktree at: $WorktreeDir"
            exit $wtExit
        }
        $worktreeCreated = $true
        $activeWorktreeBranch = $WorktreeBranch
    }
    $ExecWorkDir = $WorktreeDir
}

# 4. Prepare SummaryFile, MetaFile, and info/exclude (roll back newly created worktree if setup fails)
try {
    $SummaryFile = [System.IO.Path]::GetFullPath($SummaryFile)
    $summaryDir = Split-Path -Parent $SummaryFile
    if ($summaryDir -and -not (Test-Path -LiteralPath $summaryDir)) {
        New-Item -ItemType Directory -Path $summaryDir -Force | Out-Null
    }
    if (Test-Path -LiteralPath $SummaryFile) {
        Remove-Item -LiteralPath $SummaryFile -Force
    }

    if (-not $MetaFile) {
        if ($SummaryFile.EndsWith("-summary.md")) {
            $MetaFile = $SummaryFile.Substring(0, $SummaryFile.Length - "-summary.md".Length) + "-meta.json"
        } else {
            $MetaFile = "$SummaryFile.meta.json"
        }
    }
    $MetaFile = [System.IO.Path]::GetFullPath($MetaFile)
    $metaDir = Split-Path -Parent $MetaFile
    if ($metaDir -and -not (Test-Path -LiteralPath $metaDir)) {
        New-Item -ItemType Directory -Path $metaDir -Force | Out-Null
    }
    if (Test-Path -LiteralPath $MetaFile) {
        Remove-Item -LiteralPath $MetaFile -Force
    }

    # Auto-register .codex-tasks/ in local Git info/exclude (works for both standard repos and linked worktrees)
    if ($gitCmd) {
        $excludeProbe = Invoke-GitQuiet $ExecWorkDir @("rev-parse", "--git-path", "info/exclude")
        $excludeRel = ($excludeProbe.Output | Out-String).Trim()
        if ($excludeProbe.ExitCode -eq 0 -and $excludeRel) {
            $excludeFile = if ([System.IO.Path]::IsPathRooted($excludeRel)) {
                $excludeRel
            } else {
                [System.IO.Path]::GetFullPath((Join-Path $ExecWorkDir $excludeRel))
            }
            $excludeDir = Split-Path -Parent $excludeFile
            if ($excludeDir -and -not (Test-Path -LiteralPath $excludeDir)) {
                New-Item -ItemType Directory -Path $excludeDir -Force | Out-Null
            }
            if (-not (Test-Path -LiteralPath $excludeFile -PathType Leaf)) {
                New-Item -ItemType File -Path $excludeFile -Force | Out-Null
            }
            $existing = Get-Content -LiteralPath $excludeFile -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($existing -notcontains ".codex-tasks/") {
                Add-Content -LiteralPath $excludeFile -Value "`n# Antigravity codex-worker task artifacts`n.codex-tasks/" -Encoding UTF8
            }
        }
    }
}
catch {
    if ($worktreeCreated -and -not $codexStarted -and $WorktreeDir) {
        Write-Err "[CODEX-WORKER] Setup failed before Codex launch; removing newly created worktree: $WorktreeDir"
        [void](Invoke-GitQuiet $SourceWorkDir @("worktree", "remove", "--force", $WorktreeDir))
    }
    Write-Err "[CODEX-WORKER] Setup failed: $($_.Exception.Message)"
    exit 2
}

function Get-StringSha256([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $utf8NoBom.GetBytes($Text)
        $hash  = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash)).Replace("-", "").ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-GitDirtyCount([string]$Dir) {
    if (-not $gitCmd) { return $null }
    if ((Invoke-GitQuiet $Dir @("rev-parse", "--is-inside-work-tree")).ExitCode -ne 0) { return $null }
    $probe = Invoke-GitQuiet $Dir @("status", "--porcelain", "-uall")
    if ($probe.ExitCode -ne 0) { return $null }
    $lines = @($probe.Output | Where-Object { $_ -ne "" })
    return $lines.Count
}

function Get-GitStateFingerprint([string]$Dir) {
    if (-not $gitCmd) { return $null }
    if ((Invoke-GitQuiet $Dir @("rev-parse", "--is-inside-work-tree")).ExitCode -ne 0) { return $null }
    $statusOut = ((Invoke-GitQuiet $Dir @("status", "--porcelain", "-uall")).Output | Out-String)
    $diffOut = ""
    if ((Invoke-GitQuiet $Dir @("rev-parse", "--verify", "HEAD")).ExitCode -eq 0) {
        $diffOut = ((Invoke-GitQuiet $Dir @("diff", "HEAD", "--")).Output | Out-String)
    } else {
        $d1 = ((Invoke-GitQuiet $Dir @("diff", "--")).Output | Out-String)
        $d2 = ((Invoke-GitQuiet $Dir @("diff", "--cached", "--")).Output | Out-String)
        $diffOut = $d1 + $d2
    }
    return Get-StringSha256 ($statusOut + "`n---DIFF---`n" + $diffOut)
}

function Get-SummaryStatus([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "NONE" }
    $info = Get-Item -LiteralPath $Path
    if ($info.Length -eq 0) { return "NONE" }
    $head = Get-Content -LiteralPath $Path -TotalCount 15 -Encoding UTF8 -ErrorAction SilentlyContinue
    foreach ($line in $head) {
        if ($line -match '^[\s#*`]*STATUS:\s*(DONE|BLOCKED)(?:[\s*`]|$)') {
            return $Matches[1]
        }
    }
    return "UNKNOWN"
}

# 5. Build codex exec argument list
$codexArgs = @(
    "exec",
    "--cd", $ExecWorkDir,
    "--sandbox", $Sandbox,
    "--color", "never"
)

if ($ResumeLast) {
    $codexArgs += @("resume", "--last")
}

if ($SkipGitCheck) {
    $codexArgs += "--skip-git-repo-check"
}
if ($Model -ne "") {
    $codexArgs += @("--model", $Model)
}
if ($ReasoningEffort -ne "") {
    $codexArgs += @("-c", "model_reasoning_effort=`"$ReasoningEffort`"")
}
foreach ($img in $Image) {
    if ($img) {
        $codexArgs += @("--image", ([System.IO.Path]::GetFullPath($img)))
    }
}

$codexArgs += @("--output-last-message", $SummaryFile, "-")

Write-Host "[CODEX-WORKER] Binary  : $codexExe"
Write-Host "[CODEX-WORKER] WorkDir : $ExecWorkDir"
if ($worktreeMode) {
    Write-Host "[CODEX-WORKER] Worktree: branch=$(if ($activeWorktreeBranch) { $activeWorktreeBranch } else { '(detached)' }) | created=$worktreeCreated | source=$SourceWorkDir"
}
Write-Host "[CODEX-WORKER] Sandbox : $Sandbox | ResumeLast: $ResumeLast | Model: $(if ($Model) { $Model } else { '(default)' }) | Effort: $(if ($ReasoningEffort) { $ReasoningEffort } else { '(default)' })"
Write-Host "[CODEX-WORKER] Spec    : $SpecFile"
Write-Host "[CODEX-WORKER] Summary : $SummaryFile"
Write-Host "[CODEX-WORKER] Meta    : $MetaFile"
Write-Host "------------------------------------------------------------"

$gitDirtyBefore = Get-GitDirtyCount $ExecWorkDir
$gitFpBefore    = Get-GitStateFingerprint $ExecWorkDir
$startedUtc     = [DateTimeOffset]::UtcNow
$exitCode       = 1
$runStatus      = "interrupted"

Push-Location -LiteralPath $ExecWorkDir
try {
    $codexStarted = $true
    $specContent | & $codexExe @codexArgs
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $runStatus = "failed"
    } elseif ((Test-Path -LiteralPath $SummaryFile -PathType Leaf) -and ((Get-Item -LiteralPath $SummaryFile).Length -gt 0)) {
        $runStatus = "completed"
    } else {
        $runStatus = "completed_no_summary"
    }
}
finally {
    Pop-Location

    $finishedUtc     = [DateTimeOffset]::UtcNow
    $durationSec     = [int][Math]::Max(0, [Math]::Floor(($finishedUtc - $startedUtc).TotalSeconds))
    $summaryPresent  = (Test-Path -LiteralPath $SummaryFile -PathType Leaf) -and ((Get-Item -LiteralPath $SummaryFile).Length -gt 0)
    $summaryStatus   = Get-SummaryStatus $SummaryFile
    $gitDirtyAfter   = Get-GitDirtyCount $ExecWorkDir
    $gitFpAfter      = Get-GitStateFingerprint $ExecWorkDir
    $gitStateChanged = if ($null -ne $gitFpBefore -and $null -ne $gitFpAfter) { $gitFpBefore -ne $gitFpAfter } else { $null }

    $metaObj = [ordered]@{
        status            = $runStatus
        exit_code         = $exitCode
        launcher_pid      = $PID
        codex_pid         = $null
        started_at        = $startedUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
        finished_at       = $finishedUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
        duration_sec      = $durationSec
        work_dir          = $ExecWorkDir
        source_work_dir   = $SourceWorkDir
        worktree_mode     = $worktreeMode
        worktree_created  = $worktreeCreated
        worktree_branch   = $activeWorktreeBranch
        sandbox           = $Sandbox
        model             = $Model
        reasoning_effort  = $ReasoningEffort
        resume_last       = [bool]$ResumeLast
        spec_file         = $SpecFile
        summary_file      = $SummaryFile
        summary_present   = [bool]$summaryPresent
        summary_status    = $summaryStatus
        git_dirty_before  = $gitDirtyBefore
        git_dirty_after   = $gitDirtyAfter
        git_state_changed = $gitStateChanged
    }
    $metaJson = $metaObj | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($MetaFile, $metaJson + "`n", $utf8NoBom)
}

Write-Host "------------------------------------------------------------"
if ($exitCode -ne 0) {
    Write-Err "[CODEX-WORKER] Codex exited with non-zero code: $exitCode (receipt: $MetaFile)"
    exit $exitCode
}

if (-not ((Test-Path -LiteralPath $SummaryFile -PathType Leaf) -and ((Get-Item -LiteralPath $SummaryFile).Length -gt 0))) {
    Write-Warning "[CODEX-WORKER] Codex exited 0, but SummaryFile was missing or empty: $SummaryFile (receipt: $MetaFile)"
} else {
    Write-Host "[CODEX-WORKER] Completed successfully ($(Get-SummaryStatus $SummaryFile)). Summary: $SummaryFile | Meta: $MetaFile"
}
exit 0
