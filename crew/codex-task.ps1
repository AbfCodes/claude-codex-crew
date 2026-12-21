#Requires -Version 7.5
<#
.SYNOPSIS
  Runs one Codex job under hard limits, or queues it, and records it for the jobs board.

.DESCRIPTION
  Claude calls this instead of `codex exec`. The script, not the caller, picks the
  model and effort (from the tier), the sandbox (from the mode) and the time limit.
  It refuses jobs that break the limits in crew.json, and it follows Codex's real usage:
  when Codex is at its limit or every slot is busy, -Queue parks the job and the
  dispatcher starts it automatically once Codex resets or a slot frees up. A job that
  hits Codex's limit mid-run is put back in the queue the same way.

  Modes:
    read           read-only: research, diagnosis, summaries. Nothing is changed.
    review         Codex's code review of uncommitted changes (or -Base <branch>).
    write          Codex edits a private git worktree on branch codex/<id>; you get a patch.
    write-inplace  Codex edits the real repo. One at a time per repo.

  Exit codes: 0 done, 1 failed, 2 timed out, 3 refused by a limit, 4 bad input,
              5 Codex is at its usage limit (rerun with -Queue), 6 queued.
.PARAMETER AllowedFiles
  Comma-separated repo-relative paths or PowerShell wildcard patterns for write jobs.
  Use forward slashes (backslashes are normalised). Matching is case-insensitive.
  If omitted, defaults to allowedPaths from .crew.json. An empty list disables
  the allowlist, but forbiddenPaths from .crew.json still applies.
.PARAMETER AllowLargeDeletes
  Skip the large-deletion warning for this write job.
#>
[CmdletBinding(DefaultParameterSetName = 'New')]
param(
  [Parameter(ParameterSetName = 'New', Mandatory)][string]$Name,
  [Parameter(ParameterSetName = 'New', Mandatory)][string]$Repo,
  [Parameter(ParameterSetName = 'New', Mandatory)][ValidateSet('read', 'review', 'write', 'write-inplace')][string]$Mode,
  [Parameter(ParameterSetName = 'New')][ValidateSet('local', 'local-plus', 'bulk', 'standard', 'review', 'hard')][string]$Tier = 'standard',
  [Parameter(ParameterSetName = 'New')][ValidateSet('docs', 'tests', 'feature', 'bugfix', 'refactor', 'review', 'summary', 'research')][string]$Category,
  [Parameter(ParameterSetName = 'New')][string]$BriefFile,
  [Parameter(ParameterSetName = 'New')][string]$Base,
  [Parameter(ParameterSetName = 'New')][int]$TimeoutMin = 0,
  [Parameter(ParameterSetName = 'New')][switch]$Escalate,
  [Parameter(ParameterSetName = 'New')][string]$Session = '',
  [Parameter(ParameterSetName = 'New')][switch]$Queue,
  [Parameter(ParameterSetName = 'New')][switch]$NoLocal,
  [Parameter(ParameterSetName = 'New')][string]$AllowedFiles,
  [Parameter(ParameterSetName = 'New')][switch]$AllowLargeDeletes,
  [Parameter(ParameterSetName = 'Queued', Mandatory)][string]$RunQueued
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
$cfg = Read-CrewConfig
$telemetryEnabled = Test-CrewTelemetry $cfg
$jobTimer = if ($telemetryEnabled) { [Diagnostics.Stopwatch]::StartNew() }
$lockTimer = $routingTimer = $modelTimer = $promptTimer = $worktreeTimer = $workerTimer = $guardTimer = $patchTimer = $collectTimer = $null
$savedTelemetry = $null
New-Item -ItemType Directory -Force -Path $RunsDir | Out-Null

function Exit-Crew([int]$Code, [string]$Message) {
  Write-Output "CODEX-CREW: $Message"
  exit $Code
}

function ConvertTo-ProcessArg([string]$Arg) {
  if ($Arg -match '[\s"]') { return '"' + ($Arg -replace '"', '\"') + '"' }
  return $Arg
}

function Get-GitStatus([string]$Dir) {
  Get-GitPathList -Dir $Dir -Arguments @('status', '--porcelain', '-z', '-uall', '--no-renames')
}

function Get-InplaceDiff([string]$Dir, [string]$Entry) {
  $path = $Entry.Substring(3)
  $options = @('--no-color', '--no-ext-diff', '--no-textconv', '--submodule=short')
  if ($Entry.StartsWith('?? ')) {
    $empty = if ($IsWindows) { 'NUL' } else { '/dev/null' }
    $diff = & git -C $Dir diff @options --no-index -- $empty "./$path" 2>$null
    if ($LASTEXITCODE -notin 0, 1) { return }
  } else {
    $diff = & git --literal-pathspecs -C $Dir diff @options --no-renames HEAD -- $path 2>$null
    if ($LASTEXITCODE -ne 0) { return }
  }
  return ($diff -join "`n")
}

function Get-DiffFingerprint([string]$Text) {
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text)))
}

function Get-PatchSecret([Collections.IEnumerable]$Lines, [string]$Path) {
  $file = $null
  $lineNumber = 0
  foreach ($line in $Lines) {
    if ($line.StartsWith('diff --git ')) {
      $file = $Path; $lineNumber = 0
    } elseif ($lineNumber -eq 0 -and -not $Path -and $line -cmatch '^\+\+\+ (?<path>.+)$') {
      $headerPath = $Matches.path.TrimEnd("`t")
      if ($headerPath.StartsWith('"')) {
        $headerPath = [regex]::Replace($headerPath.Substring(1, $headerPath.Length - 2), '(?:\\[0-7]{3})+|\\[abfnrtv"\\]', {
          param($escape)
          if ($escape.Value.Length -eq 2) { return [regex]::Unescape($escape.Value) }
          $bytes = foreach ($octal in [regex]::Matches($escape.Value, '[0-7]{3}')) { [Convert]::ToByte($octal.Value, 8) }
          return [Text.Encoding]::UTF8.GetString([byte[]]$bytes)
        })
      }
      if ($headerPath.StartsWith('b/')) { $file = $headerPath.Substring(2) }
    } elseif ($line -cmatch '^@@ -\d+(?:,\d+)? \+(?<line>\d+)(?:,\d+)? @@') {
      $lineNumber = [int]$Matches.line
    } elseif ($file -and $lineNumber -gt 0) {
      if ($line.StartsWith('+')) {
        $checkEntropy = ($file -match '(?:^|/)(?:\.env(?:\.[^/]*)?|[^/]+\.env)$')
        foreach ($finding in Get-CrewSecretMatch -Text $line.Substring(1) -CheckEntropy:$checkEntropy) {
          @{ file = $file; line = $lineNumber; rule = $finding.rule; preview = $finding.preview }
        }
      }
      if ($line.StartsWith('+') -or $line.StartsWith(' ')) { $lineNumber++ }
    }
  }
}

function Get-FilePrefix([IO.Stream]$Stream, [int]$Length) {
  $reader = [IO.BinaryReader]::new($Stream, [Text.Encoding]::UTF8, $true)
  try { return ,$reader.ReadBytes($Length) } finally { $reader.Dispose() }
}

function Test-Utf8Bom([byte[]]$Bytes) {
  return $Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF
}

function Get-GuardPath([string]$Dir, [string]$Path) {
  $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Dir))
  $fullPath = [IO.Path]::GetFullPath([IO.Path]::Combine($root, $Path))
  $parent = [IO.Path]::GetDirectoryName($fullPath)
  while ($parent -and $parent -cne $root) {
    $item = Get-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
    $parent = [IO.Path]::GetDirectoryName($parent)
  }
  if ($parent) { return $fullPath }
}

function Get-GuardFile([string]$Dir, [string]$Path) {
  $fullPath = Get-GuardPath -Dir $Dir -Path $Path
  if (-not $fullPath) { return }
  $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
  if ($item -is [IO.FileInfo] -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $item.FullName }
}

function Get-GuardOriginal([string]$Dir, [string]$Revision, [string]$Path) {
  if (-not $Revision) { return }
  $entry = & git --literal-pathspecs -C $Dir ls-tree --full-tree $Revision -- $Path 2>$null
  if ($LASTEXITCODE -ne 0 -or $entry -notmatch '^100[0-7]{3} blob ') { return }
  $process = Start-GitRead -Dir $Dir -Arguments @('cat-file', 'blob', "${Revision}:$Path")
  $stream = [IO.MemoryStream]::new()
  try {
    $process.StandardOutput.BaseStream.CopyTo($stream)
    $process.WaitForExit()
    return @{ bytes = $(if ($process.ExitCode -eq 0) { ,$stream.ToArray() }) }
  } finally { $stream.Dispose(); $process.Dispose() }
}

function Get-RemovedOccurrence([string[]]$Original, [string[]]$Current) {
  $counts = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
  foreach ($value in $Current) { if ($value) { $counts[$value]++ } }
  foreach ($value in $Original) {
    if (-not $value) { continue }
    if ($counts[$value] -gt 0) { $counts[$value]-- } else { $value }
  }
}

function Test-BrokenEncoding([byte[]]$Bytes, [string]$Original) {
  try { $text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes) }
  catch [Text.DecoderFallbackException] { return $true }
  $continuation = '[\u0080-\u00BF€\u201Aƒ\u201E…†‡ˆ‰Š‹ŒŽ\u2018\u2019\u201C\u201D•–—˜™š›œžŸ]'
  $pattern = "\uFFFD|[ÃÂ]$continuation|â$continuation$continuation|â€|Â "
  $previous = @([regex]::Matches($Original, $pattern).Value)
  $current = @([regex]::Matches($text, $pattern).Value)
  return (@(Get-RemovedOccurrence -Original $current -Current $previous).Count -gt 0)
}

function Get-LargeDeletion([string]$Path, [string]$Original, [string]$Current, [double]$MaxPct) {
  $originalLines = [regex]::Matches($Original, '[^\n]*\n|[^\n]+$').Count
  if (-not $originalLines -or $Original -ceq $Current) { return }
  $headingsRemoved = @()
  if ([IO.Path]::GetExtension($Path) -in '.md', '.markdown', '.mdown', '.mkd', '.mdx') {
    $headingsRemoved = @(Get-RemovedOccurrence -Original @([regex]::Matches($Original, '(?m)^#{1,6} [^\n]*').Value) -Current @([regex]::Matches($Current, '(?m)^#{1,6} [^\n]*').Value))
  }
  $deleted = $originalLines
  if ($Current.Length) {
    $oldFile = [IO.Path]::GetTempFileName()
    $newFile = $null
    try {
      $newFile = [IO.Path]::GetTempFileName()
      [IO.File]::WriteAllText($oldFile, $Original)
      [IO.File]::WriteAllText($newFile, $Current)
      $stat = & git diff --no-index --no-ext-diff --no-textconv --text --numstat -- $oldFile $newFile
      if ($LASTEXITCODE -ne 1 -or $stat -notmatch '^\d+\t(\d+)\t') { throw "Could not count deleted lines for $Path." }
      $deleted = [int]$Matches[1]
    } finally {
      [IO.File]::Delete($oldFile)
      if ($newFile) { [IO.File]::Delete($newFile) }
    }
  }
  $pct = 100.0 * $deleted / $originalLines
  if ($pct -gt $MaxPct -or $headingsRemoved.Count) {
    return @{ file = $Path; deletedPct = $pct; headingsRemoved = $headingsRemoved }
  }
}

function Remove-OutOfScopeChange([string]$Dir, [string]$Path, [datetime]$JobStartUtc) {
  $headType = & git -C $Dir cat-file -t "HEAD:$Path" 2>$null
  if ($headType -in 'blob', 'commit') {
    & git --literal-pathspecs -C $Dir checkout HEAD -- $Path
    if ($LASTEXITCODE -ne 0) { throw "Could not restore out-of-scope path: $Path" }
  } else {
    $relativePath = $Path.TrimEnd('/')
    & git --literal-pathspecs -C $Dir rm --cached -f --ignore-unmatch --quiet -- $relativePath
    if ($LASTEXITCODE -ne 0) { throw "Could not unstage out-of-scope path: $Path" }
    $fullPath = Get-GuardPath -Dir $Dir -Path $relativePath
    if ($fullPath) {
      $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue
      if ($item) {
        if ($item.CreationTimeUtc -lt $JobStartUtc.AddSeconds(-2)) { return $false }
        if ($item.PSIsContainer -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
          throw "Refusing to remove out-of-scope directory: $Path"
        }
        Remove-Item -LiteralPath $fullPath -Force
      }
    }
  }
  return $true
}

function Test-HeadBom([string]$Dir, [string]$Path) {
  & git -C $Dir cat-file -e "HEAD:$Path" 2>$null
  if ($LASTEXITCODE -ne 0) { return $false }
  $process = Start-GitRead -Dir $Dir -Arguments @('show', "HEAD:$Path")
  try {
    $headStream = $process.StandardOutput.BaseStream
    $headPrefix = Get-FilePrefix -Stream $headStream -Length 3
    $headStream.CopyTo([IO.Stream]::Null)
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw "Could not read HEAD content for $Path." }
    return (Test-Utf8Bom -Bytes $headPrefix)
  } finally { $process.Dispose() }
}

function Read-FilePrefix([string]$File, [int]$Length) {
  $stream = [IO.File]::OpenRead($File)
  try { return ,(Get-FilePrefix -Stream $stream -Length $Length) } finally { $stream.Dispose() }
}

function Remove-IntroducedBom([string]$Dir, [string]$Path, [Collections.Generic.Dictionary[string, object]]$BeforePrefixes) {
  if ($BeforePrefixes.ContainsKey($Path) -and $null -eq $BeforePrefixes[$Path]) { return $false }
  $file = Get-GuardFile -Dir $Dir -Path $Path
  if (-not $file) { return $false }
  $prefix = Read-FilePrefix -File $file -Length 3
  if (-not (Test-Utf8Bom -Bytes $prefix)) { return $false }
  $hadBom = if ($BeforePrefixes.ContainsKey($Path)) { Test-Utf8Bom -Bytes $BeforePrefixes[$Path] }
            else { Test-HeadBom -Dir $Dir -Path $Path }
  if ($hadBom) { return $false }
  $stream = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite)
  try {
    $bytes = [byte[]]::new($stream.Length)
    $stream.ReadExactly($bytes, 0, $bytes.Length)
    if (-not (Test-Utf8Bom -Bytes $bytes) -or $bytes -contains 0) { return $false }
    try { $null = [Text.UTF8Encoding]::new($false, $true).GetCharCount($bytes) }
    catch [Text.DecoderFallbackException] { return $false }
    $stream.Position = 3
    $buffer = [byte[]]::new(65536)
    while (($count = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
      $next = $stream.Position
      $stream.Position -= $count + 3
      $stream.Write($buffer, 0, $count)
      $stream.Position = $next
    }
    $stream.SetLength($stream.Length - 3)
    return $true
  } finally { $stream.Dispose() }
}

# ---------- load a queued job, or validate a new one ----------
$fallbackFrom = $null
if ($RunQueued) {
  $runDir = Join-Path $RunsDir $RunQueued
  $jobFile = Join-Path $runDir 'job.json'
  if (-not (Test-Path -LiteralPath $jobFile)) { Exit-Crew 4 "no queued job $RunQueued" }
  $saved = Get-Content -LiteralPath $jobFile -Raw | ConvertFrom-Json -DateKind String
  if ($saved.status -ne 'queued') { Exit-Crew 4 "job $RunQueued is $($saved.status), not queued." }
  $script:CrewTelemetryOptOut = ($saved.PSObject.Properties['telemetryOptOut'])?.Value -eq $true
  if ($script:CrewTelemetryOptOut) { $telemetryEnabled = $false; $jobTimer = $null }
  $savedTelemetry = ($saved.PSObject.Properties['telemetry'])?.Value
  $id = $RunQueued
  $Name = $saved.name; $Repo = $saved.repo; $Mode = $saved.mode; $Tier = $saved.tier
  $Base = $saved.base; $TimeoutMin = [int]$saved.timeoutRequested; $Escalate = [bool]$saved.escalate; $Session = $saved.session
  $briefPath = Join-Path $runDir 'brief.md'
  $briefText = if (Test-Path -LiteralPath $briefPath) { Get-Content -LiteralPath $briefPath -Raw } else { '' }
  $gitTop = $saved.gitTop
  $attempts = [int]$saved.attempts
  $queuedAt = $saved.queuedAt
  if ($saved.category) { $Category = $saved.category }
  if ($saved.requestedTier) { $Tier = $saved.requestedTier }
  elseif ($saved.fallbackFrom) { $Tier = $saved.fallbackFrom }
  $NoLocal = [bool]$saved.noLocal
  $AllowLargeDeletes = [bool]$saved.allowLargeDeletes
  $allowedPatterns = @($saved.allowedFiles | Where-Object { $_ })
}
else {
  if (-not (Test-Path -LiteralPath $Repo -PathType Container)) { Exit-Crew 4 "folder not found: $Repo" }
  $Repo = (Resolve-Path -LiteralPath $Repo).Path
  $gitTop = Get-CrewGitTop $Repo
  if (($Mode -in @('review', 'write', 'write-inplace')) -and -not $gitTop) {
    Exit-Crew 4 "$Mode jobs need a git repository, and $Repo is not in one."
  }
  $briefText = ''
  if (($Mode -in @('read', 'write', 'write-inplace')) -and -not $BriefFile) { Exit-Crew 4 "a -BriefFile is required for $Mode jobs." }
  if ($BriefFile) {
    if (-not (Test-Path -LiteralPath $BriefFile -PathType Leaf)) { Exit-Crew 4 "brief file not found: $BriefFile" }
    $briefText = Get-Content -LiteralPath $BriefFile -Raw
    if ([string]::IsNullOrWhiteSpace($briefText)) { Exit-Crew 4 'the brief file is empty.' }
    if ($briefText.Length -gt $cfg.maxBriefChars) {
      Exit-Crew 4 "the brief is $($briefText.Length) characters; the limit is $($cfg.maxBriefChars). Point Codex at files instead of pasting them."
    }
    foreach ($finding in Get-CrewSecretMatch -Text $briefText) {
      Exit-Crew 4 "the brief seems to contain a secret (matches $($finding.rule)). Remove it and try again."
    }
  }
  if ($Escalate -and $Tier -notin 'review', 'hard') { Exit-Crew 4 '-Escalate is only allowed for the review and hard tiers.' }
  if (-not $Session) { $Session = Split-Path $Repo -Leaf }
  $id = (Get-Date).ToString('MMdd-HHmmss') + '-' + (Get-Random -Maximum 0xFFFF).ToString('x4')
  $runDir = Join-Path $RunsDir $id
  $jobFile = Join-Path $runDir 'job.json'
  $attempts = 0
  $queuedAt = $null
}

$projectProfile = $null
if ($Mode -in 'read', 'write', 'write-inplace') {
  try { $projectProfile = Read-CrewProjectProfile -GitTop $gitTop }
  catch { Exit-Crew 4 $_.Exception.Message }
}
if (-not $RunQueued) {
  $allowlist = if ($PSBoundParameters.ContainsKey('AllowedFiles')) { $AllowedFiles -split ',' } else { $projectProfile.allowedPaths }
  $allowedPatterns = @($allowlist | Where-Object { $_ } | ForEach-Object { $_.Trim().Replace('\', '/') } | Where-Object { $_ })
}
$forbiddenPatterns = @($projectProfile.forbiddenPaths | Where-Object { $_ } | ForEach-Object { $_.Trim().Replace('\', '/') } | Where-Object { $_ })

if (-not $cfg.tiers.$Tier) { Exit-Crew 4 "tier '$Tier' is not configured in crew.json." }
$categoryInferred = if (-not $Category) { $true } elseif ($RunQueued) { [bool]$saved.categoryInferred } else { $false }
if (-not $Category) { $Category = Get-CrewCategory $briefText $Mode }
$projectKey = if ($RunQueued) { $saved.projectKey } else { Get-CrewProjectKey ($gitTop ?? $Repo) }
$sourceBranch = if (-not $RunQueued -and $gitTop) {
  $branchProbe = Invoke-CrewProbe -Name git -Arguments @('-C', $gitTop, 'symbolic-ref', '--quiet', '--short', 'HEAD') -TimeoutSeconds 3
  if ($branchProbe.Ok) { $branchProbe.Output.TrimEnd([char]13, [char]10) }
}
if (-not $RunQueued) {
  Write-CrewEvent -JobId $id -Type 'job.requested' -Cfg $cfg -Fields @{
    tier = $Tier; mode = $Mode; category = $Category; categoryInferred = $categoryInferred; provider = (Get-CrewTierProvider $cfg $Tier)
  }
}
function Save-CrewJob { Write-CrewFileAtomic -Path $jobFile -Text ($job | ConvertTo-Json -Depth 5) }

function Set-CrewJobTelemetryTotal {
  if (-not $telemetryEnabled) { return }
  try {
    $jobTimer.Stop()
    $job.telemetry.totalMs = [long]$job.telemetry.activeMs + $jobTimer.ElapsedMilliseconds
  } catch { }
}

function Get-CrewDiffStat {
  $stats = @{ filesChanged = $null; linesAdded = $null; linesRemoved = $null; patchBytes = $null }
  try {
    if ($job.patch) { $stats.patchBytes = (Get-Item -LiteralPath $job.patch -ErrorAction Stop).Length }
    if ($Mode -eq 'write' -and $job.worktree) {
      $numstat = Invoke-CrewProbeCommand 'git' @('-C', $job.worktree, '-c', 'core.fsmonitor=false', 'diff', '--no-ext-diff', '--no-textconv', '--numstat', '--cached') 5000
    } elseif ($Mode -eq 'write-inplace' -and $job.repoWasDirty -eq $false -and $job.baseCommit) {
      $numstat = Invoke-CrewProbeCommand 'git' @('-C', $gitTop, '-c', 'core.fsmonitor=false', 'diff', '--no-ext-diff', '--no-textconv', '--numstat', $job.baseCommit, '--') 5000
      if ($null -eq $numstat) { return $stats }
      $untracked = Invoke-CrewProbeCommand 'git' @('-C', $gitTop, '-c', 'core.fsmonitor=false', 'ls-files', '--others', '--exclude-standard') 5000
      if ($null -eq $untracked) { return $stats }
    } elseif ($Mode -in 'read', 'review') {
      $stats.filesChanged = 0; $stats.linesAdded = 0; $stats.linesRemoved = 0
      return $stats
    } else { return $stats }
    if ($null -eq $numstat) { return $stats }
    $rows = @($numstat -split '\r?\n' | Where-Object { $_ })
    $stats.filesChanged = $rows.Count
    if ($Mode -eq 'write-inplace' -and $untracked) {
      $stats.filesChanged += @($untracked -split '\r?\n' | Where-Object { $_ }).Count
      return $stats
    }
    $stats.linesAdded = 0; $stats.linesRemoved = 0
    foreach ($row in $rows) {
      if ($row -match '^(\d+)\t(\d+)\t') {
        $stats.linesAdded += [long]$Matches[1]; $stats.linesRemoved += [long]$Matches[2]
      }
    }
  } catch { }
  return $stats
}

function Complete-CrewJobTelemetry([switch]$Started) {
  if (-not $telemetryEnabled) { return }
  try {
    if ($null -eq $job.telemetry.totalMs) { Set-CrewJobTelemetryTotal }
    $ended = Get-CrewDiffStat
    $ended.status = if ($job.status -in 'starting', 'running') { 'failed' } else { $job.status }
    foreach ($key in 'provider', 'model', 'tier', 'mode', 'category', 'routingReason', 'fallbackFrom', 'attempts', 'exitCode', 'tokens') { $ended[$key] = $job[$key] }
    $ended.totalMs = $job.telemetry.totalMs; $ended.queueWaitMs = $job.telemetry.queueWaitMs
    $ended.tokensPerSec = if ($null -ne $job.tokens -and $workerTimer -and $workerTimer.ElapsedMilliseconds -gt 0) {
      [math]::Round($job.tokens / $workerTimer.Elapsed.TotalSeconds, 2)
    }
    $ended.outOfScope = @($job.outOfScope).Count; $ended.bomStripped = @($job.bomStripped).Count
    if ($Started -and $provider -eq 'ollama') {
      $ended.ollamaPsBefore = ConvertTo-CrewOllamaSample $ollamaPsBefore $cfg
      $ended.ollamaPsAfter = ConvertTo-CrewOllamaSample (Get-CrewOllamaPs $cfg -TimeoutMs 1000) $cfg
    }
    Write-CrewEvent -JobId $id -Type 'job.ended' -Fields $ended -Cfg $cfg
  } catch { }
  if ($Started) { Start-CrewSnapshot -Snapshot system -Reason 'job_end' -JobId $id -RepoPath $Repo -Cfg $cfg }
}

# ---------- decide: run now, queue, or refuse (one runner decides at a time) ----------
$decision = 'run'; $why = $null
$queueReason = $null
$lockTimer = Start-CrewPhase 'lock_wait' $cfg
$lock = Enter-CrewLock -Name 'registry' -TimeoutMs 30000
try {
  if ($lockTimer) { $lockTimer.Stop() }
  $routingTimer = Start-CrewPhase 'routing' $cfg
  $jobs = @(Read-CrewJobs)
  if ($RunQueued -and -not ($jobs | Where-Object { $_.id -eq $id -and $_.status -eq 'queued' })) {
    Exit-Crew 4 "job $id is no longer queued."
  }
  $running = @($jobs | Where-Object { Test-JobAlive $_ })
  $runningCodex = @($running | Where-Object { $_.provider -ne 'ollama' }).Count
  $codex = Get-CodexUsage
  $codexOut = Test-CodexLimited $codex $cfg
  $codexSaver = Test-CodexSaver $codex $cfg
  $requestedTier = $Tier
  $routing = Get-CrewWorkerTier $cfg $Tier $Mode ([bool]$NoLocal) $codexSaver $codexOut -GitTop $gitTop -AllowedPatterns $allowedPatterns
  $Tier = $routing.tier
  $models = $null
  $routingReason = if (-not $routing.localTier) { $routing.reason }
  if ($RunQueued -and $saved.routingReason -eq 'scorecard-avoid') {
    $routingReason = 'scorecard-avoid'; $fallbackFrom = $saved.fallbackFrom
  } elseif ($cfg.routing.useScorecard -eq $true) {
    $candidate = $routing.localTier ?? $Tier
    if ((Get-CrewTierProvider $cfg $candidate) -eq 'ollama') {
      . (Join-Path $PSScriptRoot 'crew-analyze-lib.ps1')
      if ((Get-CrewRoutingScorecardVerdict $jobs $cfg.tiers.$candidate.model $Category $cfg) -eq 'avoid') {
        if (-not $routing.localTier) { $fallbackFrom = $Tier }
        $Tier = if ($candidate -eq 'local') { 'bulk' } else { 'standard' }
        $routing.localTier = $null; $routingReason = 'scorecard-avoid'
      }
    }
  }
  if ($routing.localTier -or (Get-CrewTierProvider $cfg $Tier) -eq 'ollama') { $models = Test-OllamaReady $cfg }
  if ($routing.localTier -and $null -ne $models) {
    if (Test-CrewLocalWorker $cfg.tiers.($routing.localTier) $models $Mode) {
      $fallbackFrom = $Tier; $Tier = $routing.localTier; $routingReason = $routing.reason
    } else { $routingReason = 'local worker missing' }
  }
  $provider = Get-CrewTierProvider $cfg $Tier
  $tierCfg = $cfg.tiers.$Tier
  $model = $tierCfg.model
  $effort = if ($Escalate) { 'xhigh' } else { $tierCfg.effort }
  $timeout = if ($TimeoutMin -gt 0) { [Math]::Min($TimeoutMin, [int]$cfg.maxTimeoutMin) } else { [int]$tierCfg.timeoutMin }
  $timeoutOverride = [int]$cfg.timeoutSeconds
  $timeoutSec = if ($timeoutOverride -gt 0) { $timeoutOverride } else { $timeout * 60 }
  $job = [ordered]@{
    id = $id; name = $Name; session = $Session; repo = $Repo; gitTop = $gitTop; projectKey = $projectKey
    mode = $Mode; tier = $Tier; provider = $provider; fallbackFrom = $fallbackFrom; model = $model; effort = $effort; timeoutMin = $timeout; timeoutSec = $timeoutSec
    category = $Category; categoryInferred = $categoryInferred
    timeoutRequested = $TimeoutMin; escalate = [bool]$Escalate; base = $Base
    noLocal = [bool]$NoLocal -or $routingReason -eq 'scorecard-avoid'; routingReason = $routingReason; requestedTier = $requestedTier
    status = 'starting'; reason = $null; queuedAt = $queuedAt; started = (Get-Date).ToString('s'); ended = $null; durationSec = $null
    runnerPid = $PID; codexPid = $null; exitCode = $null; tokens = $null; attempts = $attempts
    worktree = $null; branch = $null; sourceBranch = $sourceBranch; baseCommit = $null; repoWasDirty = $null
    filesChanged = @(); patch = $null; cleaned = $false
    profile = ($null -ne $projectProfile); allowedFiles = $allowedPatterns; forbidden = @(); outOfScope = @(); bomStripped = @(); blockedSecrets = @()
    allowLargeDeletes = [bool]$AllowLargeDeletes; encodingBroken = @(); largeDeletes = @()
  }
  $today = (Get-Date).ToString('yyyy-MM-dd')

  if ($provider -eq 'ollama') {
    $localLimit = [int]$cfg.maxLocalConcurrent
    $runningLocal = @($running | Where-Object { $_.provider -eq 'ollama' }).Count
    if ($null -eq $models) { $decision = 'wait'; $queueReason = 'ollama_unavailable'; $why = 'Ollama is not ready.' }
    elseif ($runningLocal -ge $localLimit) { $decision = 'wait'; $queueReason = 'local_slots'; $why = "$runningLocal local jobs are already running (limit $localLimit)." }
  }
  elseif ($codexOut) {
    $resetAt = Get-CodexResetTime $codex $cfg
    $decision = 'wait'; $queueReason = 'codex_limit'; $why = "Codex is at its usage limit until $(Format-At -When $resetAt)."
  }
  elseif ($runningCodex -ge [int]$cfg.maxConcurrent) {
    $decision = 'wait'; $queueReason = 'codex_slots'; $why = "$runningCodex Codex jobs are already running (limit $($cfg.maxConcurrent))."
  }
  elseif ($Tier -eq 'hard') {
    $hardToday = @($jobs | Where-Object { $_.tier -eq 'hard' -and $_.status -notin 'refused', 'queued' -and "$($_.started)".StartsWith($today) -and $_.id -ne $id })
    if ($hardToday.Count -ge [int]$cfg.hardPerDay) {
      $decision = 'refuse'; $why = "the hard tier has been used $($hardToday.Count) times today (limit $($cfg.hardPerDay)). Use the standard tier or ask the user."
    }
    elseif ($codexSaver) {
      $decision = 'refuse'; $why = 'Codex is in saver mode, so the hard tier is blocked. Use the standard tier.'
    }
  }
  if ($decision -eq 'run' -and $Mode -eq 'write-inplace') {
    $busy = @($running | Where-Object { $_.mode -eq 'write-inplace' -and $_.gitTop -eq $gitTop })
    if ($busy.Count -gt 0) { $decision = 'wait'; $queueReason = 'repo_busy'; $why = "job $($busy[0].id) is already editing $gitTop in place." }
  }
  if ($routingTimer) { $routingTimer.Stop() }

  if ($script:CrewTelemetryOptOut -or (-not $RunQueued -and -not $telemetryEnabled)) { $job.telemetryOptOut = $true }
  if ($telemetryEnabled) {
    $previous = ($savedTelemetry ?? [pscustomobject]@{}).PSObject.Properties
    $queueWaitMs = [long]($previous['queueWaitMs']?.Value ?? 0)
    $queuedTs = $previous['queuedTs']?.Value
    $requeuedTs = $previous['requeuedTs']?.Value
    $requeuedAt = $previous['requeuedAt']?.Value
    if ($RunQueued -and $decision -eq 'run') {
      $queueStart = [datetime]::MinValue
      $queueStartTs = if ($requeuedTs) { $requeuedTs } elseif (-not $requeuedAt) { $queuedTs }
      if ($null -ne $queueStartTs) {
        $queueWaitMs += [math]::Max(0L, [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - [long]$queueStartTs)
      } elseif ([datetime]::TryParse(($requeuedAt ?? $queuedAt), [ref]$queueStart)) {
        $queueWaitMs += [long][math]::Max(0, ((Get-Date) - $queueStart).TotalMilliseconds)
      }
    }
    $activeMs = [long]($previous['activeMs']?.Value ?? 0)
    $job.telemetry = @{ totalMs = $null; activeMs = $activeMs; queueWaitMs = $queueWaitMs; phases = $script:CrewTelemetryPhases }
    $job.telemetry.phases.lock_wait = $lockTimer.ElapsedMilliseconds
    $job.telemetry.phases.routing = $routingTimer.ElapsedMilliseconds
    if ($queuedTs) { $job.telemetry.queuedTs = $queuedTs }
    if ($requeuedTs) { $job.telemetry.requeuedTs = $requeuedTs }
    if ($requeuedAt) { $job.telemetry.requeuedAt = $requeuedAt }
  } elseif ($null -ne $savedTelemetry) {
    $job.telemetry = $savedTelemetry
  }

  New-Item -ItemType Directory -Force -Path $runDir | Out-Null
  if ($decision -eq 'wait' -and ($Queue -or $RunQueued)) {
    $job.status = 'queued'; $job.reason = $why; $job.runnerPid = $null; $job.started = $null
    if (-not $job.queuedAt) {
      $now = [DateTimeOffset]::Now
      $job.queuedAt = $now.ToString('s')
      if ($telemetryEnabled) { $job.telemetry.queuedTs = $now.ToUnixTimeMilliseconds() }
    }
    if ($briefText -and -not $RunQueued) { Set-Content -LiteralPath (Join-Path $runDir 'brief.md') -Value $briefText -Encoding utf8 }
    Save-CrewJob
  }
  elseif ($decision -ne 'run') {
    $job.status = 'refused'; $job.reason = $why; $job.ended = (Get-Date).ToString('s'); $job.runnerPid = $null
    Set-CrewJobTelemetryTotal
    Save-CrewJob
  }
  else {
    Save-CrewJob
  }
}
finally { Exit-CrewLock -Stream $lock }
Stop-CrewPhase -Name 'lock_wait' -Timer $lockTimer -JobId $id -Cfg $cfg
Stop-CrewPhase -Name 'routing' -Timer $routingTimer -JobId $id -Cfg $cfg

if ($job.status -eq 'queued') {
  if (-not $RunQueued) { Write-CrewEvent -JobId $id -Type 'job.queued' -Fields @{ reason = $queueReason } -Cfg $cfg }
  $d = Start-CrewDispatcher
  if ($RunQueued) { Exit-Crew 6 "job $id stays queued: $why" }
  Exit-Crew 6 "QUEUED job $id '$Name': $why It starts automatically when a worker is available (dispatcher $d). Watch it with codex-jobs.ps1."
}
if ($job.status -eq 'refused') { Complete-CrewJobTelemetry }
if ($decision -eq 'wait') {
  $code = if ($provider -eq 'codex' -and $codexOut) { 5 } else { 3 }
  Exit-Crew $code "refused job '$Name': $why Rerun with -Queue to start it automatically later."
}
if ($decision -eq 'refuse') { Exit-Crew 3 "refused job '$Name': $why" }
if ($RunQueued) { Write-CrewEvent -JobId $id -Type 'job.dispatched' -Cfg $cfg }
Write-CrewEvent -JobId $id -Type 'job.started' -Fields @{ provider = $provider; model = $model; tier = $Tier } -Cfg $cfg
Start-CrewSnapshot -Snapshot system -Reason 'job_start' -JobId $id -RepoPath $Repo -Cfg $cfg
if ($provider -eq 'codex') { Start-CrewSnapshot -Snapshot network -Reason 'codex_start' -JobId $id -Cfg $cfg }
$ollamaPsBefore = if ($provider -eq 'ollama') { Get-CrewOllamaPs $cfg -TimeoutMs 1000 }
try {
if ($routingReason -eq 'scorecard-avoid') { Write-Output "Scorecard: using Codex $Tier (scorecard-avoid)." }
elseif ($routingReason -eq 'local worker missing') { Write-Output "Local model or Node.js missing: using Codex $Tier. Run crew doctor." }
elseif ($fallbackFrom) { Write-Output "Fallback: $fallbackFrom -> $Tier (Ollama, $routingReason)." }
if ($provider -eq 'ollama') {
  $modelTimer = Start-CrewPhase 'model_ensure' $cfg
  try {
    if (-not (Test-CrewLocalNode $Mode)) { throw 'Local write jobs need Node.js on PATH.' }
    Initialize-CrewLocalModel $cfg $tierCfg $models
  }
  catch {
    $job.status = 'refused'; $job.reason = $_.Exception.Message; $job.ended = (Get-Date).ToString('s'); $job.runnerPid = $null
    Stop-CrewPhase -Name 'model_ensure' -Timer $modelTimer -JobId $id -Cfg $cfg
    Set-CrewJobTelemetryTotal
    Save-CrewJob
    Exit-Crew 3 "refused job '$Name': $($job.reason)"
  }
  finally { if ($modelTimer -and $modelTimer.IsRunning) { Stop-CrewPhase -Name 'model_ensure' -Timer $modelTimer -JobId $id -Cfg $cfg } }
}

# ---------- build the prompt Codex receives on stdin ----------
$promptTimer = Start-CrewPhase 'prompt_build' $cfg
$editTool = if ($provider -eq 'ollama') { 'the edit_file and create_file tools' } else { 'apply_patch' }
$reins = @"
You are a contractor working under a lead engineer (Claude) who reviews every change you make before it is kept.

Rules for this job:
- Do only what the brief asks. Do not refactor, rename, reformat or 'improve' anything outside it.
- Touch only the files and folders the brief names. If you need to touch others, stop and explain why instead.
- Follow the project's existing style, structure and naming. Keep the change small and readable.
- Write text files as UTF-8 without a BOM.
- Edit files with $editTool; never write file contents with shell commands such as Set-Content, Out-File, echo or redirection.
- Add or update tests for behaviour you change when the project has tests.
- Do not run git commit, push, checkout, switch, reset, stash or rebase, and do not change branches.
- Do not install packages or add dependencies unless the brief says you may.
- Do not open, print or copy secrets (.env files, keys, tokens, credentials).
- If you are blocked or the brief is unclear, stop and say what is missing. Do not guess.
- End your final message with these four headings:
  ## Changed files   (each file, one line on why; "none" if you changed nothing)
  ## Verified        (what you ran and the result)
  ## Not verified    (what you could not check, and why)
  ## Questions       (anything the lead must decide; "none" if nothing)
"@
$prompt = switch ($Mode) {
  'read' { $reins + "`n- This is a READ-ONLY job. Do not create, edit or delete any file.`n`n# Brief`n`n" + $briefText }
  'review' {
    # The built-in review takes a target flag or a custom prompt, not both.
    if (-not $briefText -and $provider -eq 'codex') { '' }
    else {
      $target = if ($Base) { "Review the changes on the current branch compared with '$Base' (git diff $Base...HEAD)." }
                else { 'Review the uncommitted changes in this repository: staged, unstaged and untracked files (git status, git diff HEAD).' }
      $rules = if ($provider -eq 'ollama') { $reins + "`n`n" } else { '' }
      $rules + $target + "`n" + @'
Report real problems only: bugs, wrong behaviour, crashes, security issues, data loss, broken edge cases, missing tests for changed behaviour.
Do not modify any file. For each finding give: file:line, severity (high/medium/low), the concrete failing scenario, and a suggested fix.
Skip style nits. End with a one-line verdict: "ship it", "fix first" or "needs rethink".
'@ + "`nExtra instructions from the lead:`n" + $briefText
    }
  }
  default { $reins + "`n`n# Brief`n`n" + $briefText }
}
if ($null -ne $projectProfile) {
  $prompt += "`n`n## Project profile`n"
  $verifyCommands = @(foreach ($check in 'test', 'lint', 'typecheck', 'build') {
    if ($projectProfile.$check) { "- ${check}: $($projectProfile.$check)" }
  })
  if ($verifyCommands.Count) { $prompt += "`nRun these to verify:`n" + ($verifyCommands -join "`n") + "`n" }
  if ($projectProfile.notes) { $prompt += "`nNotes: $($projectProfile.notes)`n" }
}
$promptFile = Join-Path $runDir 'prompt.md'
Set-Content -LiteralPath $promptFile -Value $prompt -Encoding utf8
if ($briefText -and -not $RunQueued) { Set-Content -LiteralPath (Join-Path $runDir 'brief.md') -Value $briefText -Encoding utf8 }
Stop-CrewPhase -Name 'prompt_build' -Timer $promptTimer -JobId $id -Cfg $cfg

# ---------- prepare the working folder ----------
$workDir = $Repo
$beforeStatus = @()
$pathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
$beforePrefixes = [Collections.Generic.Dictionary[string, object]]::new($pathComparer)
$beforeFiles = [Collections.Generic.Dictionary[string, object]]::new($pathComparer)
$beforeDiffs = [Collections.Generic.Dictionary[string, string]]::new($pathComparer)
if ($gitTop) {
  $beforeStatus = @(if ($Mode -eq 'write-inplace') { Get-GitStatus -Dir $gitTop }
                   else { & git -C $gitTop status --porcelain 2>$null })
  $job.repoWasDirty = ($beforeStatus.Count -gt 0)
  $job.baseCommit = (& git -C $gitTop rev-parse HEAD 2>$null)
}
if ($Mode -eq 'write') {
  $worktreeTimer = Start-CrewPhase 'worktree_create' $cfg
  $wt = Join-Path $runDir 'wt'
  $branch = "codex/$id"
  if (Test-Path -LiteralPath $wt) { & git -C $gitTop worktree remove --force $wt 2>&1 | Out-Null }
  & git -C $gitTop branch -D $branch 2>&1 | Out-Null
  $out = & git -C $gitTop worktree add -q -b $branch $wt HEAD 2>&1
  $worktreeExit = $LASTEXITCODE
  Stop-CrewPhase -Name 'worktree_create' -Timer $worktreeTimer -JobId $id -Cfg $cfg
  if ($worktreeExit -ne 0) {
    $job.status = 'failed'; $job.reason = "git worktree add failed: $out"; $job.ended = (Get-Date).ToString('s')
    Set-CrewJobTelemetryTotal
    Save-CrewJob
    Exit-Crew 1 $job.reason
  }
  $job.worktree = $wt; $job.branch = $branch
  # Ask git where the folder sits inside the repo. Comparing paths breaks when they reach
  # the repo through different routes, such as macOS's /var -> /private/var symlink.
  $prefix = "$(& git -C $Repo rev-parse --show-prefix 2>$null)".Trim().TrimEnd('/')
  $workDir = if (-not $prefix) { $wt } else { Join-Path $wt $prefix }
}
elseif ($Mode -eq 'write-inplace') {
  foreach ($entry in $beforeStatus) {
    $path = $entry.Substring(3)
    $beforeDiff = Get-InplaceDiff -Dir $gitTop -Entry $entry
    if ($null -ne $beforeDiff) { $beforeDiffs[$path] = Get-DiffFingerprint -Text $beforeDiff }
    $file = Get-GuardFile -Dir $gitTop -Path $path
    $beforePrefixes[$path] = [byte[]]::new(0)
    if ($file) {
      $beforeFiles[$path] = @{ bytes = $null }
      try {
        $beforePrefixes[$path] = Read-FilePrefix -File $file -Length 3
      }
      catch [IO.IOException], [UnauthorizedAccessException] { $beforePrefixes[$path] = $null }
      try {
        if (-not ($forbiddenPatterns | Where-Object { $path -ieq $_ -or $path -like $_ }) -and
            (-not $allowedPatterns.Count -or ($allowedPatterns | Where-Object { $path -ieq $_ -or $path -like $_ }))) {
          $beforeFiles[$path].bytes = [IO.File]::ReadAllBytes($file)
        }
      }
      catch [IO.IOException], [UnauthorizedAccessException] { }
    }
  }
}

# ---------- run Codex ----------
$resultFile = Join-Path $runDir 'result.md'
$logFile = Join-Path $runDir 'log.txt'
$errFile = Join-Path $runDir 'stderr.txt'
Remove-Item -LiteralPath $resultFile -ErrorAction SilentlyContinue
$launch = Get-CodexLaunch
$sandbox = if ($Mode -in 'read', 'review') { 'read-only' } else { 'workspace-write' }

$cargs = $launch.PrefixArgs + @('exec', '--color', 'never', '-m', $model, '-c', "model_reasoning_effort=$effort", '-s', $sandbox, '-o', $resultFile)
if ($provider -eq 'ollama') {
  $cargs += @('--oss', '--local-provider', 'ollama', '--ignore-user-config', '--ephemeral', '-c', 'approval_policy="never"')
  foreach ($feature in 'apps', 'plugins', 'browser_use', 'browser_use_external', 'computer_use', 'goals', 'image_generation', 'multi_agent') {
    $cargs += @('--disable', $feature)
  }
  $catalogFile = Join-Path $runDir 'model-catalog.json'
  Write-CrewLocalCatalog -Path $catalogFile -Tier $tierCfg
  $cargs += @('-c', "model_catalog_json=$($catalogFile | ConvertTo-Json)", '-c', 'web_search="disabled"')
  if ($Mode -in 'write', 'write-inplace') {
    $editArgs = ConvertTo-Json -Compress -InputObject @((Join-Path $PSScriptRoot 'crew-edit-mcp.mjs'), $workDir)
    $cargs += @('-c', 'mcp_servers.crew.command="node"', '-c', "mcp_servers.crew.args=$editArgs",
      '-c', 'mcp_servers.crew.required=true', '-c', 'mcp_servers.crew.default_tools_approval_mode="approve"')
  }
  if ($IsWindows) { $cargs += @('-c', 'windows.sandbox="elevated"') }
  $cargs += @('-C', $workDir)
  if ($Mode -eq 'read') { $cargs += '--skip-git-repo-check' }
  $cargs += '-'
} else {
  switch ($Mode) {
    'review' {
      $cargs += 'review'
      if ($briefText) { $cargs += '-' }
      elseif ($Base) { $cargs += @('--base', $Base) }
      else { $cargs += '--uncommitted' }
    }
    'read' { $cargs += @('-C', $workDir, '--skip-git-repo-check', '-') }
    default { $cargs += @('-C', $workDir, '-') }
  }
}
$argLine = ($cargs | ForEach-Object { ConvertTo-ProcessArg $_ }) -join ' '

$job.status = 'running'; $job.attempts = $attempts + 1; Save-CrewJob
$workerTimer = Start-CrewPhase 'worker_run' $cfg
$t0 = Get-Date
$window = @{}
if ($provider -eq 'ollama') { $window.Environment = @{ CODEX_OSS_BASE_URL = "$(Get-CrewOllamaUrl $cfg)/v1"; PYTHONUTF8 = '1' } }
if ($IsWindows) { $window.NoNewWindow = $true }
$jobStartUtc = [DateTime]::UtcNow
$proc = Start-Process -FilePath $launch.FilePath -ArgumentList $argLine -WorkingDirectory $workDir `
  -RedirectStandardInput $promptFile -RedirectStandardOutput $logFile -RedirectStandardError $errFile `
  @window -PassThru
$null = $proc.Handle   # keeps ExitCode readable after the process ends
$job.codexPid = $proc.Id; Save-CrewJob

$finished = $proc.WaitForExit($timeoutSec * 1000)
if (-not $finished) {
  Stop-CrewProcessTree $proc
  $limit = if ($timeoutOverride -gt 0) { "$timeoutSec-second" } else { "$timeout-minute" }
  $job.status = 'timeout'; $job.reason = "stopped after the $limit limit"
}
else {
  $job.exitCode = $proc.ExitCode
  $job.status = if ($proc.ExitCode -eq 0) { 'done' } else { 'failed' }
}
$job.ended = (Get-Date).ToString('s')
$job.durationSec = [int]((Get-Date) - $t0).TotalSeconds
Stop-CrewPhase -Name 'worker_run' -Timer $workerTimer -JobId $id -Cfg $cfg

# ---------- collect what happened ----------
$collectTimer = Start-CrewPhase 'collect' $cfg
$allLog = ((Get-Content -LiteralPath $logFile -Raw -ErrorAction SilentlyContinue) + "`n" + (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue))
$m = [regex]::Matches($allLog, 'tokens used\s*\r?\n\s*([\d,]+)')
if ($m.Count -gt 0) { $job.tokens = [int]($m[$m.Count - 1].Groups[1].Value -replace ',', '') }

# Hit Codex's usage limit mid-run: remember until when, and put the job back in the queue.
$codexAfter = if ($provider -eq 'codex') { Get-CodexUsage }
$hitLimit = ($provider -eq 'codex') -and ($job.status -eq 'failed') -and (($allLog -match '(?i)(usage limit|rate limit|hit your limit|limit reached|try again (at|in))') -or $codexAfter.reached)
if ($hitLimit) {
  # Codex states the reset in its error, e.g. "try again at 4:24 AM". Trust that over a stale log.
  $now = Get-Date
  $until = ConvertFrom-CodexRetryTime -Text $allLog -Now $now
  if (-not $until) { $until = Get-CodexResetTime -Codex $codexAfter -Cfg $cfg }
  if (-not $until -or $until -le $now) { $until = $now.AddMinutes(30) }
  Set-CodexLimited -Until $until -Reason 'Codex reported a usage limit'
  if ($job.attempts -lt [int]$cfg.maxLimitRetries) {
    if ($job.worktree) {
      & git -C $gitTop worktree remove --force $job.worktree 2>&1 | Out-Null
      & git -C $gitTop branch -D $job.branch 2>&1 | Out-Null
      $job.worktree = $null; $job.branch = $null
    }
    $job.status = 'queued'; $job.reason = "Codex hit its usage limit (reset: $(Format-At -When $until)); requeued"
    $job.runnerPid = $null; $job.started = $null; $job.ended = $null
    Stop-CrewPhase -Name 'collect' -Timer $collectTimer -JobId $id -Cfg $cfg
    if ($telemetryEnabled) {
      Set-CrewJobTelemetryTotal
      $job.telemetry.activeMs = $job.telemetry.totalMs
      $job.telemetry.requeuedTs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }
    Write-CrewEvent -JobId $id -Type 'job.queued' -Fields @{ reason = 'codex_limit' } -Cfg $cfg
    Save-CrewJob
    $d = Start-CrewDispatcher
    Exit-Crew 6 "job $id hit Codex's usage limit (reset: $(Format-At -When $until)) and was requeued. It restarts when an eligible worker is available (dispatcher $d)."
  }
  $job.reason = "Codex hit its usage limit $($job.attempts) times; giving up"
}

$discarded = @()
$leftInPlace = @()
$forbiddenDiscarded = @()
$forbiddenLeftInPlace = @()
$encodingRestored = @()
$encodingLeftInPlace = @()
$guardsFailed = $false
if ($Mode -in 'write', 'write-inplace') {
  $maxDeletePct = if ($null -eq $cfg.guards.maxDeletePct) { 30 } else { $cfg.guards.maxDeletePct }
  if ($collectTimer) { $collectTimer.Stop() }
  $guardTimer = Start-CrewPhase 'guard_check' $cfg
  try {
    $guardDir = if ($Mode -eq 'write') { $job.worktree } else { $gitTop }
    $changedPaths = @(Get-GitStatus -Dir $guardDir | ForEach-Object { $_.Substring(3) } | Select-Object -Unique)
    $job.forbidden = @(foreach ($path in $changedPaths) {
      if ($forbiddenPatterns | Where-Object { $path -ieq $_ -or $path -like $_ }) { $path }
    })
    if ($allowedPatterns.Count -gt 0) {
      $job.outOfScope = @(foreach ($path in $changedPaths) {
        if ($path -cnotin $job.forbidden -and -not ($allowedPatterns | Where-Object { $path -ieq $_ -or $path -like $_ })) { $path }
      })
    }
    $guardedPaths = $job.forbidden + $job.outOfScope
    foreach ($path in $guardedPaths) {
      if (-not $beforePrefixes.ContainsKey($path) -and (Remove-OutOfScopeChange -Dir $guardDir -Path $path -JobStartUtc $jobStartUtc)) {
        if ($path -cin $job.forbidden) { $forbiddenDiscarded += $path } else { $discarded += $path }
      } else {
        if ($path -cin $job.forbidden) { $forbiddenLeftInPlace += $path } else { $leftInPlace += $path }
      }
    }
    foreach ($path in $changedPaths) {
      if ($path -cin $guardedPaths) { continue }
      if (Remove-IntroducedBom -Dir $guardDir -Path $path -BeforePrefixes $beforePrefixes) { $job.bomStripped += $path }
      $original = if ($beforePrefixes.ContainsKey($path)) { $beforeFiles[$path] }
                  else { Get-GuardOriginal -Dir $guardDir -Revision $job.baseCommit -Path $path }
      if ($null -eq $original) { continue }
      $oldBytes = $original.bytes
      if ($null -ne $oldBytes -and [Array]::IndexOf($oldBytes, [byte]0) -ge 0) { continue }
      $file = Get-GuardFile -Dir $guardDir -Path $path
      if ($file) {
        try { $newBytes = [IO.File]::ReadAllBytes($file) }
        catch [IO.IOException], [UnauthorizedAccessException] { continue }
      }
      elseif (-not (Test-Path -LiteralPath (Join-Path $guardDir $path))) { $newBytes = [byte[]]::new(0) }
      else { continue }
      if ($null -ne $oldBytes -and $oldBytes.Length -eq $newBytes.Length -and
          [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($oldBytes)) -ceq [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($newBytes))) { continue }
      $oldText = ''
      if ($null -ne $oldBytes) {
        try { $oldText = [Text.UTF8Encoding]::new($false, $true).GetString($oldBytes) }
        catch [Text.DecoderFallbackException] { continue }
      }
      if ($file -and (Test-BrokenEncoding -Bytes $newBytes -Original $oldText)) {
        $job.encodingBroken += $path
        if ($null -ne $oldBytes) {
          [IO.File]::WriteAllBytes($file, $oldBytes)
          $encodingRestored += $path
        } else { $encodingLeftInPlace += $path }
        continue
      }
      if (-not $AllowLargeDeletes -and $null -ne $oldBytes -and [Array]::IndexOf($newBytes, [byte]0) -lt 0) {
        $oldText = $oldText.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
        $newText = [Text.Encoding]::UTF8.GetString($newBytes).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
        $job.largeDeletes += @(Get-LargeDeletion -Path $path -Original $oldText -Current $newText -MaxPct $maxDeletePct)
      }
    }
  } catch {
    $guardsFailed = $true
    $job.status = 'failed'; $job.reason = "Output guard failed: $($_.Exception.Message)"
  }
  Stop-CrewPhase -Name 'guard_check' -Timer $guardTimer -JobId $id -Cfg $cfg
  if ($collectTimer) { $collectTimer.Start() }
}

$secretScanFailed = $false
$job.blockedSecrets = @()
if ($Mode -eq 'write' -and -not $guardsFailed) {
  $excludedPaths = @(($leftInPlace + $forbiddenLeftInPlace) | ForEach-Object { ":(exclude,literal)$_" })
  & git -C $job.worktree add -A -- @excludedPaths 2>$null | Out-Null
  $job.filesChanged = @(Get-GitPathList -Dir $job.worktree -Arguments @('diff', '--cached', '--name-only', '-z', '--no-renames'))
  if ($job.filesChanged.Count -gt 0) {
    if ($collectTimer) { $collectTimer.Stop() }
    $patchTimer = Start-CrewPhase 'patch_write' $cfg
    $patch = Join-Path $runDir 'changes.patch'
    & git -C $job.worktree -c core.quotePath=false diff --cached --binary --no-color --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/ "--output=$patch" 2>$null
    if ($LASTEXITCODE -eq 0) {
      $job.patch = $patch
      try { $job.blockedSecrets = @(Get-PatchSecret -Lines ([IO.File]::ReadLines($patch))) }
      catch { $secretScanFailed = $true }
    } else { $secretScanFailed = $true }
    Stop-CrewPhase -Name 'patch_write' -Timer $patchTimer -JobId $id -Cfg $cfg
    if ($collectTimer) { $collectTimer.Start() }
  }
}
elseif ($Mode -eq 'write-inplace') {
  $afterStatus = @(Get-GitStatus -Dir $gitTop)
  $job.filesChanged = @(foreach ($entry in $afterStatus) {
    $path = $entry.Substring(3)
    $diff = Get-InplaceDiff -Dir $gitTop -Entry $entry
    if ($entry -cin $beforeStatus) {
      if ($null -eq $diff -and -not $beforeDiffs.ContainsKey($path)) { continue }
      if ($null -ne $diff -and $beforeDiffs.ContainsKey($path) -and $beforeDiffs[$path] -ceq (Get-DiffFingerprint -Text $diff)) { continue }
    }
    $path
    if ($null -eq $diff) { $secretScanFailed = $true }
    else {
      try { $job.blockedSecrets += @(Get-PatchSecret -Lines ($diff -split '\r?\n') -Path $path) }
      catch { $secretScanFailed = $true }
    }
  })
}
if ($job.status -eq 'failed' -and -not $job.reason) {
  $job.reason = if ($job.blockedSecrets.Count -or $secretScanFailed) { 'Worker failed; diagnostic output withheld.' }
                else { ($allLog -split "`r?`n") | Where-Object { $_ -match '(?i)error' } | Select-Object -Last 1 }
}
if ($job.status -eq 'done') { $job.reason = $routingReason }
Stop-CrewPhase -Name 'collect' -Timer $collectTimer -JobId $id -Cfg $cfg
Set-CrewJobTelemetryTotal
Save-CrewJob
} finally {
  try {
    if ($promptTimer -and $promptTimer.IsRunning) { Stop-CrewPhase -Name 'prompt_build' -Timer $promptTimer -JobId $id -Cfg $cfg }
    if ($worktreeTimer -and $worktreeTimer.IsRunning) { Stop-CrewPhase -Name 'worktree_create' -Timer $worktreeTimer -JobId $id -Cfg $cfg }
    if ($workerTimer -and $workerTimer.IsRunning) { Stop-CrewPhase -Name 'worker_run' -Timer $workerTimer -JobId $id -Cfg $cfg }
    if ($guardTimer -and $guardTimer.IsRunning) { Stop-CrewPhase -Name 'guard_check' -Timer $guardTimer -JobId $id -Cfg $cfg }
    if ($patchTimer -and $patchTimer.IsRunning) { Stop-CrewPhase -Name 'patch_write' -Timer $patchTimer -JobId $id -Cfg $cfg }
    if ($collectTimer -and $collectTimer.IsRunning) { Stop-CrewPhase -Name 'collect' -Timer $collectTimer -JobId $id -Cfg $cfg }
    Complete-CrewJobTelemetry -Started
  } catch { }
  if ($job.ended -or $job.status -eq 'queued') { $null = Start-CrewUsageRefresh }
}

# ---------- report back to the caller ----------
$dur = '{0}m{1:00}s' -f [int][Math]::Floor($job.durationSec / 60), ($job.durationSec % 60)
$worker = if ($provider -eq 'ollama') { 'Local' } else { 'Codex' }
Write-Output "=== $worker job $id '$Name': $($job.status.ToUpper()) | $model @ $effort | $Mode | $dur | tokens: $($job.tokens) ==="
if ($job.reason) { Write-Output "Reason: $($job.reason)" }
if ($provider -eq 'codex') {
  Write-Output ("Codex usage now: 5 h {0} (resets {1}), week {2}" -f (Format-Pct $codexAfter.fiveHour), (Format-At -When $codexAfter.fiveHourResets), (Format-Pct $codexAfter.weekly))
}
if ($job.repoWasDirty -and $Mode -eq 'write') {
  Write-Output 'Note: the repo had uncommitted changes. Codex worked from the last commit and did not see them.'
}
if ($Mode -in 'write', 'write-inplace') {
  $list = if ($job.filesChanged.Count) { $job.filesChanged -join ', ' } else { 'none' }
  Write-Output "Files changed: $list"
}
if ($discarded.Count) { Write-Output "Out of scope, discarded: $($discarded -join ', ')" }
if ($leftInPlace.Count) { Write-Output "Out of scope, left in place (not created by this job or dirty before it): $($leftInPlace -join ', ')" }
if ($forbiddenDiscarded.Count) { Write-Output "Forbidden by .crew.json, discarded: $($forbiddenDiscarded -join ', ')" }
if ($forbiddenLeftInPlace.Count) { Write-Output "Forbidden by .crew.json, left in place (not created by this job or dirty before it): $($forbiddenLeftInPlace -join ', ')" }
if ($job.bomStripped.Count) { Write-Output "BOM stripped: $($job.bomStripped -join ', ')" }
if ($encodingRestored.Count) { Write-Output "Encoding broken, restored: $($encodingRestored -join ', ')" }
if ($encodingLeftInPlace.Count) { Write-Output "Encoding broken, original unknown: $($encodingLeftInPlace -join ', ')" }
if ($job.largeDeletes.Count) { Write-Output "Large deletions (review before applying): $($job.largeDeletes.file -join ', ')" }
if ($secretScanFailed) { Write-Output 'Secret scan incomplete; do not apply the patch.' }
if ($job.blockedSecrets.Count) {
  Write-Output 'Secrets found, patch blocked:'
  foreach ($finding in $job.blockedSecrets) { Write-Output ('  {0}:{1} {2} ({3})' -f $finding.file, $finding.line, $finding.rule, $finding.preview) }
}
if ($job.patch) {
  Write-Output "Patch: $($job.patch)"
  Write-Output "Review: git -C `"$($job.worktree)`" diff --cached"
  if (-not $secretScanFailed -and -not $job.blockedSecrets.Count) {
    Write-Output "Apply after review: git -C `"$gitTop`" apply --3way `"$($job.patch)`""
  }
}
Write-Output '--- Codex result ---'
if ($job.blockedSecrets.Count -or $secretScanFailed) { Write-Output '(worker output withheld because it may contain secrets)' }
elseif (Test-Path -LiteralPath $resultFile) { Get-Content -LiteralPath $resultFile -TotalCount 200 }
else {
  Write-Output '(no final message) Last log lines:'
  ($allLog -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 15
}
exit $(switch ($job.status) { 'done' { 0 } 'timeout' { 2 } default { 1 } })
