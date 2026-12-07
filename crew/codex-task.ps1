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
#>
[CmdletBinding(DefaultParameterSetName = 'New')]
param(
  [Parameter(ParameterSetName = 'New', Mandatory)][string]$Name,
  [Parameter(ParameterSetName = 'New', Mandatory)][string]$Repo,
  [Parameter(ParameterSetName = 'New', Mandatory)][ValidateSet('read', 'review', 'write', 'write-inplace')][string]$Mode,
  [Parameter(ParameterSetName = 'New')][ValidateSet('local', 'local-plus', 'bulk', 'standard', 'review', 'hard')][string]$Tier = 'standard',
  [Parameter(ParameterSetName = 'New')][string]$BriefFile,
  [Parameter(ParameterSetName = 'New')][string]$Base,
  [Parameter(ParameterSetName = 'New')][int]$TimeoutMin = 0,
  [Parameter(ParameterSetName = 'New')][switch]$Escalate,
  [Parameter(ParameterSetName = 'New')][string]$Session = '',
  [Parameter(ParameterSetName = 'New')][switch]$Queue,
  [Parameter(ParameterSetName = 'New')][switch]$NoLocal,
  [Parameter(ParameterSetName = 'Queued', Mandatory)][string]$RunQueued
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
$cfg = Read-CrewConfig
New-Item -ItemType Directory -Force -Path $RunsDir | Out-Null

function Exit-Crew([int]$Code, [string]$Message) {
  Write-Output "CODEX-CREW: $Message"
  exit $Code
}

function Get-GitTop([string]$Dir) {
  $top = & git -C $Dir rev-parse --show-toplevel 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $top) { return $null }
  return [IO.Path]::GetFullPath($top.Trim())
}

function ConvertTo-ProcessArg([string]$Arg) {
  if ($Arg -match '[\s"]') { return '"' + ($Arg -replace '"', '\"') + '"' }
  return $Arg
}

# ---------- load a queued job, or validate a new one ----------
$fallbackFrom = $null
if ($RunQueued) {
  $runDir = Join-Path $RunsDir $RunQueued
  $jobFile = Join-Path $runDir 'job.json'
  if (-not (Test-Path -LiteralPath $jobFile)) { Exit-Crew 4 "no queued job $RunQueued" }
  $saved = Get-Content -LiteralPath $jobFile -Raw | ConvertFrom-Json -DateKind String
  if ($saved.status -ne 'queued') { Exit-Crew 4 "job $RunQueued is $($saved.status), not queued." }
  $id = $RunQueued
  $Name = $saved.name; $Repo = $saved.repo; $Mode = $saved.mode; $Tier = $saved.tier
  $Base = $saved.base; $TimeoutMin = [int]$saved.timeoutRequested; $Escalate = [bool]$saved.escalate; $Session = $saved.session
  $briefPath = Join-Path $runDir 'brief.md'
  $briefText = if (Test-Path -LiteralPath $briefPath) { Get-Content -LiteralPath $briefPath -Raw } else { '' }
  $gitTop = $saved.gitTop
  $attempts = [int]$saved.attempts
  $queuedAt = $saved.queuedAt
  if ($saved.fallbackFrom) { $Tier = $saved.fallbackFrom }
  $NoLocal = [bool]$saved.noLocal
}
else {
  if (-not (Test-Path -LiteralPath $Repo -PathType Container)) { Exit-Crew 4 "folder not found: $Repo" }
  $Repo = (Resolve-Path -LiteralPath $Repo).Path
  $gitTop = Get-GitTop $Repo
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
    $secretPatterns = @(
      'sk-[A-Za-z0-9_-]{20,}', 'ghp_[A-Za-z0-9]{30,}', 'github_pat_[A-Za-z0-9_]{30,}',
      'AKIA[0-9A-Z]{16}', 'xox[baprs]-[A-Za-z0-9-]{10,}', '-----BEGIN [A-Z ]*PRIVATE KEY-----'
    )
    foreach ($pat in $secretPatterns) {
      if ($briefText -cmatch $pat) { Exit-Crew 4 "the brief seems to contain a secret (matches $pat). Remove it and try again." }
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

if (-not $cfg.tiers.$Tier) { Exit-Crew 4 "tier '$Tier' is not configured in crew.json." }
function Save-CrewJob { $job | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $jobFile -Encoding utf8 }

# ---------- decide: run now, queue, or refuse (one runner decides at a time) ----------
$decision = 'run'; $why = $null
$lock = Enter-CrewLock 'registry' 30000
try {
  $jobs = @(Read-CrewJobs)
  if ($RunQueued -and -not ($jobs | Where-Object { $_.id -eq $id -and $_.status -eq 'queued' })) {
    Exit-Crew 4 "job $id is no longer queued."
  }
  $running = @($jobs | Where-Object { Test-JobAlive $_ })
  $runningCodex = @($running | Where-Object { $_.provider -ne 'ollama' }).Count
  $codex = Get-CodexUsage
  $codexOut = Test-CodexLimited $codex $cfg
  $codexSaver = Test-CodexSaver $codex $cfg
  $routing = Get-CrewWorkerTier $cfg $Tier $Mode ([bool]$NoLocal) $codexSaver $codexOut
  $Tier = $routing.tier
  $models = $null
  $routingReason = $null
  if ($routing.localTier -or (Get-CrewTierProvider $cfg $Tier) -eq 'ollama') { $models = Test-OllamaReady $cfg }
  if ($routing.localTier -and $null -ne $models) {
    $fallbackFrom = $Tier; $Tier = $routing.localTier; $routingReason = $routing.reason
  }
  $provider = Get-CrewTierProvider $cfg $Tier
  $tierCfg = $cfg.tiers.$Tier
  $model = $tierCfg.model
  $effort = if ($Escalate) { 'xhigh' } else { $tierCfg.effort }
  $timeout = if ($TimeoutMin -gt 0) { [Math]::Min($TimeoutMin, [int]$cfg.maxTimeoutMin) } else { [int]$tierCfg.timeoutMin }
  $timeoutOverride = [int]$cfg.timeoutSeconds
  $timeoutSec = if ($timeoutOverride -gt 0) { $timeoutOverride } else { $timeout * 60 }
  $job = [ordered]@{
    id = $id; name = $Name; session = $Session; repo = $Repo; gitTop = $gitTop
    mode = $Mode; tier = $Tier; provider = $provider; fallbackFrom = $fallbackFrom; model = $model; effort = $effort; timeoutMin = $timeout; timeoutSec = $timeoutSec
    timeoutRequested = $TimeoutMin; escalate = [bool]$Escalate; base = $Base; noLocal = [bool]$NoLocal; routingReason = $routingReason
    status = 'starting'; reason = $null; queuedAt = $queuedAt; started = (Get-Date).ToString('s'); ended = $null; durationSec = $null
    runnerPid = $PID; codexPid = $null; exitCode = $null; tokens = $null; attempts = $attempts
    worktree = $null; branch = $null; baseCommit = $null; repoWasDirty = $null
    filesChanged = @(); patch = $null; cleaned = $false
  }
  $today = (Get-Date).ToString('yyyy-MM-dd')

  if ($provider -eq 'ollama') {
    $localLimit = [int]$cfg.maxLocalConcurrent
    $runningLocal = @($running | Where-Object { $_.provider -eq 'ollama' }).Count
    if ($null -eq $models) { $decision = 'wait'; $why = 'Ollama is not ready.' }
    elseif ($runningLocal -ge $localLimit) { $decision = 'wait'; $why = "$runningLocal local jobs are already running (limit $localLimit)." }
  }
  elseif ($codexOut) {
    $resetAt = Get-CodexResetTime $codex $cfg
    $decision = 'wait'; $why = "Codex is at its usage limit until $(Format-At $resetAt)."
  }
  elseif ($runningCodex -ge [int]$cfg.maxConcurrent) {
    $decision = 'wait'; $why = "$runningCodex Codex jobs are already running (limit $($cfg.maxConcurrent))."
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
    if ($busy.Count -gt 0) { $decision = 'wait'; $why = "job $($busy[0].id) is already editing $gitTop in place." }
  }

  New-Item -ItemType Directory -Force -Path $runDir | Out-Null
  if ($decision -eq 'wait' -and ($Queue -or $RunQueued)) {
    $job.status = 'queued'; $job.reason = $why; $job.runnerPid = $null; $job.started = $null
    if (-not $job.queuedAt) { $job.queuedAt = (Get-Date).ToString('s') }
    if ($briefText -and -not $RunQueued) { Set-Content -LiteralPath (Join-Path $runDir 'brief.md') -Value $briefText -Encoding utf8 }
    Save-CrewJob
  }
  elseif ($decision -ne 'run') {
    $job.status = 'refused'; $job.reason = $why; $job.ended = (Get-Date).ToString('s'); $job.runnerPid = $null
    Save-CrewJob
  }
  else {
    Save-CrewJob
  }
}
finally { Exit-CrewLock $lock }

if ($job.status -eq 'queued') {
  $d = Start-CrewDispatcher
  if ($RunQueued) { Exit-Crew 6 "job $id stays queued: $why" }
  Exit-Crew 6 "QUEUED job $id '$Name': $why It starts automatically when a worker is available (dispatcher $d). Watch it with codex-jobs.ps1."
}
if ($decision -eq 'wait') {
  $code = if ($provider -eq 'codex' -and $codexOut) { 5 } else { 3 }
  Exit-Crew $code "refused job '$Name': $why Rerun with -Queue to start it automatically later."
}
if ($decision -eq 'refuse') { Exit-Crew 3 "refused job '$Name': $why" }
if ($fallbackFrom) { Write-Output "Fallback: $fallbackFrom -> $Tier (Ollama, $routingReason)." }
if ($provider -eq 'ollama') {
  try { Initialize-CrewLocalModel $cfg $tierCfg $models }
  catch {
    $job.status = 'refused'; $job.reason = $_.Exception.Message; $job.ended = (Get-Date).ToString('s'); $job.runnerPid = $null
    Save-CrewJob
    Exit-Crew 3 "refused job '$Name': $($job.reason)"
  }
}

# ---------- build the prompt Codex receives on stdin ----------
$reins = @'
You are a contractor working under a lead engineer (Claude) who reviews every change you make before it is kept.

Rules for this job:
- Do only what the brief asks. Do not refactor, rename, reformat or "improve" anything outside it.
- Touch only the files and folders the brief names. If you need to touch others, stop and explain why instead.
- Follow the project's existing style, structure and naming. Keep the change small and readable.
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
'@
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
$promptFile = Join-Path $runDir 'prompt.md'
Set-Content -LiteralPath $promptFile -Value $prompt -Encoding utf8
if ($briefText -and -not $RunQueued) { Set-Content -LiteralPath (Join-Path $runDir 'brief.md') -Value $briefText -Encoding utf8 }

# ---------- prepare the working folder ----------
$workDir = $Repo
$beforeStatus = @()
if ($gitTop) {
  $beforeStatus = @(& git -C $gitTop status --porcelain 2>$null)
  $job.repoWasDirty = ($beforeStatus.Count -gt 0)
  $job.baseCommit = (& git -C $gitTop rev-parse HEAD 2>$null)
}
if ($Mode -eq 'write') {
  $wt = Join-Path $runDir 'wt'
  $branch = "codex/$id"
  if (Test-Path -LiteralPath $wt) { & git -C $gitTop worktree remove --force $wt 2>&1 | Out-Null }
  & git -C $gitTop branch -D $branch 2>&1 | Out-Null
  $out = & git -C $gitTop worktree add -q -b $branch $wt HEAD 2>&1
  if ($LASTEXITCODE -ne 0) {
    $job.status = 'failed'; $job.reason = "git worktree add failed: $out"; $job.ended = (Get-Date).ToString('s'); Save-CrewJob
    Exit-Crew 1 $job.reason
  }
  $job.worktree = $wt; $job.branch = $branch
  # Ask git where the folder sits inside the repo. Comparing paths breaks when they reach
  # the repo through different routes, such as macOS's /var -> /private/var symlink.
  $prefix = "$(& git -C $Repo rev-parse --show-prefix 2>$null)".Trim().TrimEnd('/')
  $workDir = if (-not $prefix) { $wt } else { Join-Path $wt $prefix }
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
$t0 = Get-Date
$window = @{}
if ($provider -eq 'ollama') { $window.Environment = @{ CODEX_OSS_BASE_URL = "$(Get-CrewOllamaUrl $cfg)/v1" } }
if ($IsWindows) { $window.NoNewWindow = $true }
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

# ---------- collect what happened ----------
$allLog = ((Get-Content -LiteralPath $logFile -Raw -ErrorAction SilentlyContinue) + "`n" + (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue))
$m = [regex]::Matches($allLog, 'tokens used\s*\r?\n\s*([\d,]+)')
if ($m.Count -gt 0) { $job.tokens = [int]($m[$m.Count - 1].Groups[1].Value -replace ',', '') }

# Hit Codex's usage limit mid-run: remember until when, and put the job back in the queue.
$codexAfter = if ($provider -eq 'codex') { Get-CodexUsage }
$hitLimit = ($provider -eq 'codex') -and ($job.status -eq 'failed') -and (($allLog -match '(?i)(usage limit|rate limit|hit your limit|limit reached|try again (at|in))') -or $codexAfter.reached)
if ($hitLimit) {
  $until = Get-CodexResetTime $codexAfter $cfg
  # Codex states the reset in its error, e.g. "try again at 4:24 AM". Trust that over a stale log.
  $said = [regex]::Match($allLog, '(?i)try again at (\d{1,2}:\d{2}\s*[AP]M)')
  if ($said.Success) {
    $t = [datetime]::ParseExact(($said.Groups[1].Value -replace '\s+', ' ').ToUpper(), 'h:mm tt', [Globalization.CultureInfo]::InvariantCulture)
    $at = (Get-Date).Date.Add($t.TimeOfDay)
    if ($at -lt (Get-Date)) { $at = $at.AddDays(1) }
    $until = $at
  }
  if (-not $until -or $until -lt (Get-Date)) { $until = (Get-Date).AddMinutes(30) }
  Set-CodexLimited $until 'Codex reported a usage limit'
  if ($job.attempts -lt [int]$cfg.maxLimitRetries) {
    if ($job.worktree) {
      & git -C $gitTop worktree remove --force $job.worktree 2>&1 | Out-Null
      & git -C $gitTop branch -D $job.branch 2>&1 | Out-Null
      $job.worktree = $null; $job.branch = $null
    }
    $job.status = 'queued'; $job.reason = "Codex hit its usage limit (reset at $(Format-At $until)); requeued"
    $job.runnerPid = $null; $job.started = $null; $job.ended = $null
    Save-CrewJob
    $d = Start-CrewDispatcher
    Exit-Crew 6 "job $id hit Codex's usage limit and was requeued. It restarts when an eligible worker is available (dispatcher $d)."
  }
  $job.reason = "Codex hit its usage limit $($job.attempts) times; giving up"
}

if ($Mode -eq 'write') {
  & git -C $job.worktree add -A 2>$null | Out-Null
  $job.filesChanged = @(& git -C $job.worktree diff --cached --name-only 2>$null)
  if ($job.filesChanged.Count -gt 0) {
    $patch = Join-Path $runDir 'changes.patch'
    & git -C $job.worktree diff --cached --binary "--output=$patch" 2>$null
    $job.patch = $patch
  }
}
elseif ($Mode -eq 'write-inplace') {
  $afterStatus = @(& git -C $gitTop status --porcelain 2>$null)
  $job.filesChanged = @($afterStatus | Where-Object { $_ -notin $beforeStatus } | ForEach-Object { $_.Substring(3) })
}
if ($job.status -eq 'failed' -and -not $job.reason) {
  $job.reason = (($allLog -split "`r?`n") | Where-Object { $_ -match '(?i)error' } | Select-Object -Last 1)
}
if ($job.status -eq 'done') { $job.reason = $routingReason }
Save-CrewJob

# ---------- report back to the caller ----------
$dur = '{0}m{1:00}s' -f [int][Math]::Floor($job.durationSec / 60), ($job.durationSec % 60)
$worker = if ($provider -eq 'ollama') { 'Local' } else { 'Codex' }
Write-Output "=== $worker job $id '$Name': $($job.status.ToUpper()) | $model @ $effort | $Mode | $dur | tokens: $($job.tokens) ==="
if ($job.reason) { Write-Output "Reason: $($job.reason)" }
if ($provider -eq 'codex') {
  Write-Output ("Codex usage now: 5 h {0} (resets {1}), week {2}" -f (Format-Pct $codexAfter.fiveHour), (Format-At $codexAfter.fiveHourResets), (Format-Pct $codexAfter.weekly))
}
if ($job.repoWasDirty -and $Mode -eq 'write') {
  Write-Output 'Note: the repo had uncommitted changes. Codex worked from the last commit and did not see them.'
}
if ($Mode -in 'write', 'write-inplace') {
  $list = if ($job.filesChanged.Count) { $job.filesChanged -join ', ' } else { 'none' }
  Write-Output "Files changed: $list"
}
if ($job.patch) {
  Write-Output "Patch: $($job.patch)"
  Write-Output "Review: git -C `"$($job.worktree)`" diff --cached"
  Write-Output "Apply after review: git -C `"$gitTop`" apply --3way `"$($job.patch)`""
}
Write-Output '--- Codex result ---'
if (Test-Path -LiteralPath $resultFile) { Get-Content -LiteralPath $resultFile -TotalCount 200 }
else {
  Write-Output '(no final message) Last log lines:'
  ($allLog -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 15
}
exit $(switch ($job.status) { 'done' { 0 } 'timeout' { 2 } default { 1 } })
