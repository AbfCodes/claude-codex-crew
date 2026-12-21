#Requires -Version 7.5
<#
.SYNOPSIS
  Jobs board for Codex work started by Claude through codex-task.ps1.

.EXAMPLE
  pwsh -File codex-jobs.ps1                 # recent jobs and today's totals
  pwsh -File codex-jobs.ps1 -Watch          # live board, refreshes every 2 seconds (Ctrl+C to stop)
  pwsh -File codex-jobs.ps1 -Show 1206-1530 # one job: brief, result, changed files (an ID prefix is enough)
  pwsh -File codex-jobs.ps1 -Cancel 1206-1530 # cancel a queued job
  pwsh -File codex-jobs.ps1 -Clean 1206-1530  # remove a finished write job's worktree and branch
  pwsh -File codex-jobs.ps1 -Clean finished   # the same for every finished write job
  pwsh -File codex-jobs.ps1 -Prune -DryRun    # preview removal of old finished jobs
  pwsh -File codex-jobs.ps1 -Verdict 1208-000920-a7f8 -Result rejected -Reason 'out-of-scope file and added BOM'
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
  [Parameter(ParameterSetName = 'List')][int]$Last = 15,
  [Parameter(ParameterSetName = 'List')][switch]$Watch,
  [Parameter(ParameterSetName = 'List')][int]$Interval = 2,
  [Parameter(ParameterSetName = 'Show', Mandatory)][string]$Show,
  [Parameter(ParameterSetName = 'Cancel', Mandatory)][string]$Cancel,
  [Parameter(ParameterSetName = 'Clean', Mandatory)][string]$Clean,
  [Parameter(ParameterSetName = 'Prune', Mandatory)][switch]$Prune,
  [Parameter(ParameterSetName = 'Prune')][int]$OlderThanDays,
  [Parameter(ParameterSetName = 'Prune')][switch]$DryRun,
  [Parameter(ParameterSetName = 'Verdict', Mandatory)][string]$Verdict,
  [Parameter(ParameterSetName = 'Verdict', Mandatory)][AllowEmptyString()][string]$Result,
  [Parameter(ParameterSetName = 'Verdict')][string]$Reason,
  [Parameter(ParameterSetName = 'Verdict')][switch]$TestsPassed
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
. (Join-Path $PSScriptRoot 'crew-review-lib.ps1')
$cfg = Read-CrewConfig

function Get-CrewJobs {
  Read-CrewJobs | ForEach-Object {
    $state = if ($_.status -in 'starting', 'running' -and -not (Test-JobAlive $_)) { 'lost' } else { $_.status }
    $_ | Add-Member -NotePropertyName state -NotePropertyValue $state -Force
    $_
  } | Sort-Object { if ($_.started) { $_.started } else { $_.queuedAt } } -Descending
}

function Format-Span([double]$Seconds) {
  $s = [int]$Seconds
  if ($s -lt 60) { return "${s}s" }
  if ($s -lt 3600) { return '{0}m{1:00}s' -f [int][Math]::Floor($s / 60), ($s % 60) }
  return '{0}h{1:00}m' -f [int][Math]::Floor($s / 3600), [int][Math]::Floor(($s % 3600) / 60)
}

function Format-Cell([string]$Text, [int]$Width) {
  if ($null -eq $Text) { $Text = '' }
  if ($Text.Length -gt $Width) { return $Text.Substring(0, [Math]::Max(0, $Width - 1)) + '…' }
  return $Text.PadRight($Width)
}

function Get-StateColor([string]$State) {
  switch ($State) {
    'running' { $PSStyle.Foreground.Yellow }
    'starting' { $PSStyle.Foreground.Yellow }
    'queued' { $PSStyle.Foreground.Cyan }
    'done' { $PSStyle.Foreground.Green }
    'failed' { $PSStyle.Foreground.Red }
    'timeout' { $PSStyle.Foreground.Magenta }
    'lost' { $PSStyle.Foreground.Red }
    default { $PSStyle.Foreground.BrightBlack }
  }
}

function Get-Board {
  $jobs = @(Get-CrewJobs)
  $today = (Get-Date).ToString('yyyy-MM-dd')
  $todays = @($jobs | Where-Object { "$($_.started)".StartsWith($today) })
  $running = @($jobs | Where-Object { $_.state -in 'starting', 'running' })
  $hard = @($todays | Where-Object { $_.tier -eq 'hard' -and $_.status -ne 'refused' })
  $tokens = ($todays | Where-Object { $_.provider -ne 'ollama' } | Measure-Object -Property tokens -Sum).Sum
  $runningLocal = @($running | Where-Object { $_.provider -eq 'ollama' }).Count
  $localState = if ($null -ne (Test-OllamaReady $cfg)) { 'up' } else { 'down' }
  $refused = @($todays | Where-Object { $_.status -eq 'refused' }).Count
  $width = 120
  try { $width = [Math]::Max(100, $Host.UI.RawUI.WindowSize.Width) } catch { }

  $r = $PSStyle.Reset; $b = $PSStyle.Bold; $dim = $PSStyle.Foreground.BrightBlack
  $lines = [System.Collections.Generic.List[string]]::new()
  $lines.Add("${b}Codex crew${r}  $dim$(Get-Date -Format 'HH:mm:ss')$r")
  $queuedN = @($jobs | Where-Object { $_.state -eq 'queued' }).Count
  $claude = Get-ClaudeUsage; $codex = Get-CodexUsage; $mode = Get-CrewMode $claude $codex $cfg
  $lines.Add(("Claude 5 h {0} (resets {1}), {2}    Codex 5 h {3} (resets {4}), {5}    Mode: {6}{7}{8}" -f `
        (Format-Pct $claude.fiveHour), (Format-At -When $claude.fiveHourResets), (Format-CrewWeek $claude $mode.claudePace),
        (Format-Pct $codex.fiveHour), (Format-At -When $codex.fiveHourResets), (Format-CrewWeek $codex $mode.codexPace), $b, $mode.mode, $r))
  if ($mode.codexOut) { $lines.Add("Codex limit until $(Format-At -When $mode.codexResets)") }
  $lines.Add("Local: Ollama $localState, $runningLocal/$($cfg.maxLocalConcurrent) running")
  $lines.Add(("Codex running {0}/{1}   Queued {2}   Hard tier today {3}/{4}   Jobs today {5}   Refused today {6}   Codex tokens today {7:N0}" -f `
        ($running.Count - $runningLocal), $cfg.maxConcurrent, $queuedN, $hard.Count, $cfg.hardPerDay, $todays.Count, $refused, [double]$tokens))
  $lines.Add('')
  $taskWidth = [Math]::Max(20, $width - 107)
  $hdr = (Format-Cell 'ID' 17) + (Format-Cell 'STATE' 9) + (Format-Cell 'PROVIDER' 9) + (Format-Cell 'TIER' 11) + (Format-Cell 'MODEL @ EFFORT' 22) +
         (Format-Cell 'MODE' 14) + (Format-Cell 'TIME' 9) + (Format-Cell 'TOKENS' 9) + (Format-Cell 'FILES' 6) + (Format-Cell 'TASK  (session)' $taskWidth)
  $lines.Add("$b$hdr$r")
  if ($jobs.Count -eq 0) { $lines.Add("${dim}No Codex jobs yet.$r") }
  foreach ($j in ($jobs | Select-Object -First $Last)) {
    $secs = if ($j.durationSec) { $j.durationSec }
            elseif ($j.state -in 'starting', 'running') { ((Get-Date) - [datetime]$j.started).TotalSeconds }
            elseif ($j.state -eq 'queued' -and $j.queuedAt) { ((Get-Date) - [datetime]$j.queuedAt).TotalSeconds }
            else { 0 }
    $time = if ($j.status -eq 'refused') { '-' } else { Format-Span $secs }
    $files = if ($j.mode -in 'write', 'write-inplace' -and $j.status -ne 'refused') { "$(@($j.filesChanged).Count)" } else { '-' }
    $task = "$($j.name)  ($($j.session))"
    if ($j.status -eq 'refused' -and $j.reason) { $task = "$($j.name): $($j.reason)" }
    $row = (Format-Cell $j.id 17) + (Get-StateColor $j.state) + (Format-Cell $j.state 9) + $r +
           (Format-Cell $(if ($j.provider -eq 'ollama') { 'local' } else { 'codex' }) 9) +
           (Format-Cell $j.tier 11) + (Format-Cell "$($j.model) @ $($j.effort)" 22) + (Format-Cell $j.mode 14) +
           (Format-Cell $time 9) + (Format-Cell $(if ($j.tokens) { '{0:N0}' -f $j.tokens } else { '-' }) 9) +
           (Format-Cell $files 6) + (Format-Cell $task $taskWidth)
    $lines.Add($row)
  }
  $lines.Add('')
  $lines.Add("${dim}Details: codex-jobs.ps1 -Show <id>    Live: codex-jobs.ps1 -Watch    Folder: $RunsDir$r")
  return $lines -join "`n"
}

function Find-CrewJob([string]$Prefix) {
  $hits = @(Get-CrewJobs | Where-Object { $_.id.StartsWith($Prefix) })
  if ($hits.Count -eq 0) { throw "No job ID starts with '$Prefix'." }
  if ($hits.Count -gt 1) { throw "'$Prefix' matches $($hits.Count) jobs: $($hits.id -join ', '). Give more of the ID." }
  return $hits[0]
}

function Remove-CrewWorktree($Job, [switch]$RequireSuccess) {
  if ($Job.mode -ne 'write' -or -not $Job.worktree) { return "skip $($Job.id): not a worktree job" }
  if ($Job.state -in 'starting', 'running') { return "skip $($Job.id): still running" }
  if ($Job.cleaned) { return "skip $($Job.id): already cleaned" }
  if (Test-Path -LiteralPath $Job.worktree) {
    & git -C $Job.gitTop worktree remove --force $Job.worktree 2>&1 | Out-Null
    if ($RequireSuccess -and $LASTEXITCODE -ne 0) { throw 'could not remove worktree' }
  }
  & git -C $Job.gitTop worktree prune 2>&1 | Out-Null
  if ($RequireSuccess -and $LASTEXITCODE -ne 0) { throw 'could not prune worktree records' }
  $branchExists = $true
  if ($RequireSuccess) {
    $branchExists = & git -C $Job.gitTop branch --list $Job.branch 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'could not check branch' }
  }
  if ($branchExists) {
    & git -C $Job.gitTop branch -D $Job.branch 2>&1 | Out-Null
    if ($RequireSuccess -and $LASTEXITCODE -ne 0) { throw 'could not remove branch' }
  }
  $f = Join-Path $Job.dir 'job.json'
  $raw = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -DateKind String
  $raw.cleaned = $true
  Write-CrewFileAtomic -Path $f -Text ($raw | ConvertTo-Json -Depth 5)
  return "cleaned $($Job.id): removed worktree and branch $($Job.branch) (patch and logs kept in $($Job.dir))"
}

function Remove-OldCrewJobs([int]$Days, [switch]$Preview) {
  if ($Days -lt 0) { throw 'Prune retention must not be negative.' }
  $cutoff = [DateTimeOffset]::Now.AddDays(-$Days)
  $count = 0; $bytes = 0L
  $runs = Get-Item -LiteralPath $RunsDir -ErrorAction SilentlyContinue
  if ($runs -and (-not $runs.PSIsContainer -or ($runs.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
    throw "Not a regular runs directory: $RunsDir"
  }
  foreach ($job in (Read-CrewJobs)) {
    $ended = [DateTimeOffset]::MinValue
    if ($job.status -notin 'done', 'failed', 'timeout', 'refused' -or
        -not [DateTimeOffset]::TryParse($job.ended, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$ended) -or
        $ended -ge $cutoff) { continue }
    $pruneLock = $null
    try {
      $pruneLock = Enter-CrewLock -Name registry -TimeoutMs 30000
      $folder = Get-Item -LiteralPath $job.dir -Force
      if (-not $folder.PSIsContainer -or $folder.Parent.FullName -cne $runs.FullName -or
          ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'not a regular job folder inside runs' }
      $checkSaved = {
        foreach ($name in 'apply-journal', 'apply-undo') {
          try { $null = [IO.File]::GetAttributes((Join-Path $folder.FullName $name)) }
          catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { continue }
          throw "An earlier version left saved files in $(Join-Path $folder.FullName $name); nothing will be done with them."
        }
        if (Get-Item -LiteralPath (Join-Path $folder.FullName 'branch-wt') -Force -ErrorAction SilentlyContinue) { throw 'the private branch worktree still exists' }
      }
      & $checkSaved
      $size = [long](Get-ChildItem -LiteralPath $folder.FullName -Recurse -Force -File | Measure-Object -Property Length -Sum).Sum
      if ($job.mode -eq 'write' -and -not $job.cleaned -and ($job.worktree -or $job.branch)) {
        if ($job.worktree -ne (Join-Path $folder.FullName 'wt') -or $job.branch -cne "codex/$($folder.Name)") {
          throw 'unexpected worktree path or branch name'
        }
        $worktree = Get-Item -LiteralPath $job.worktree -Force -ErrorAction SilentlyContinue
        $record = Get-Item -LiteralPath (Join-Path $folder.FullName 'job.json') -Force
        if (($worktree.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ($record.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'worktree or job record is a link' }
        if (-not $Preview) { $null = Remove-CrewWorktree $job -RequireSuccess }
      }
      if ($Preview) { "would prune $($job.id): $size bytes" }
      else {
        & $checkSaved
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
        "pruned $($job.id): $size bytes"
      }
      $count++; $bytes += $size
    }
    catch { "skip $($job.id): $($_.Exception.Message)" }
    finally { if ($pruneLock) { Exit-CrewLock $pruneLock } }
  }
  if ($Preview) { "Would prune $count job(s); $bytes bytes would be freed." }
  else { "Pruned $count job(s); $bytes bytes freed." }
}

switch ($PSCmdlet.ParameterSetName) {
  'Cancel' {
    $lock = Enter-CrewLock -Name 'registry' -TimeoutMs 30000
    try {
      $hits = @(Read-CrewJobs | Where-Object { $_.id -and $_.id.StartsWith($Cancel) })
      if ($hits.Count -ne 1) {
        $message = if ($hits.Count) { "'$Cancel' matches multiple jobs. Give more of the ID." } else { "No job ID starts with '$Cancel'." }
        [Console]::Error.WriteLine($message); exit 4
      }
      $job = $hits[0]
      if ($job.status -ne 'queued') { [Console]::Error.WriteLine("Job $($job.id) is $($job.status), not queued."); exit 4 }
      $path = Join-Path $job.dir 'job.json'
      $job.PSObject.Properties.Remove('dir')
      $job | Add-Member -NotePropertyMembers @{ status = 'cancelled'; ended = [DateTimeOffset]::UtcNow.ToString('o'); reason = 'Cancelled by the user' } -Force
      Write-CrewFileAtomic -Path $path -Text ($job | ConvertTo-Json -Depth 20)
      Write-CrewEvent -JobId $job.id -Type 'job.cancelled' -Fields @{ status = $job.status; reason = $job.reason; provider = $job.provider; model = $job.model; tier = $job.tier } -Cfg $cfg
      "Cancelled $($job.id)."
    } finally { Exit-CrewLock -Stream $lock }
  }
  'Verdict' {
    $saved = Set-CrewVerdict $Verdict $Result -Reason $Reason -TestsPassed ([bool]$TestsPassed) -Cfg $cfg
    if ($saved.error) { [Console]::Error.WriteLine($saved.error); exit 4 }
  }
  'Show' {
    $j = Find-CrewJob $Show
    $j | Select-Object id, name, session, state, reason, mode, tier, model, effort, timeoutMin, started, ended, durationSec,
      tokens, repo, worktree, branch, repoWasDirty, filesChanged, patch, cleaned | Format-List
    foreach ($part in @(@('Brief', 'brief.md', 60), @('Result', 'result.md', 200))) {
      $p = Join-Path $j.dir $part[1]
      if (Test-Path -LiteralPath $p) { "----- $($part[0]) -----"; Get-Content -LiteralPath $p -TotalCount $part[2] }
    }
    if ($j.worktree -and -not $j.cleaned -and (Test-Path -LiteralPath $j.worktree)) {
      '----- Diff summary -----'; & git -C $j.worktree diff --cached --stat
    }
    if ($j.state -in 'failed', 'timeout', 'lost') {
      '----- Last log lines -----'
      Get-Content -LiteralPath (Join-Path $j.dir 'stderr.txt') -Tail 20 -ErrorAction SilentlyContinue
    }
  }
  'Clean' {
    $targets = if ($Clean -eq 'finished') {
      @(Get-CrewJobs | Where-Object { $_.mode -eq 'write' -and -not $_.cleaned -and $_.state -notin 'starting', 'running' })
    } else { @(Find-CrewJob $Clean) }
    if ($targets.Count -eq 0) { 'Nothing to clean.' }
    foreach ($t in $targets) { Remove-CrewWorktree $t }
  }
  'Prune' {
    if ($Prune) {
      if (-not $PSBoundParameters.ContainsKey('OlderThanDays')) {
        $OlderThanDays = if ($null -eq $cfg.pruneAfterDays) { 14 } else { $cfg.pruneAfterDays }
      }
      Remove-OldCrewJobs $OlderThanDays -Preview:$DryRun
    }
  }
  default {
    if (-not $Watch) { Get-Board; return }
    while ($true) {
      $board = Get-Board
      try { Clear-Host } catch { }
      Write-Host $board
      Start-Sleep -Seconds $Interval
    }
  }
}
