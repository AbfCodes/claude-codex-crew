#Requires -Version 7.5
<#
.SYNOPSIS
  Jobs board for Codex work started by Claude through codex-task.ps1.

.EXAMPLE
  pwsh -File codex-jobs.ps1                 # recent jobs and today's totals
  pwsh -File codex-jobs.ps1 -Watch          # live board, refreshes every 2 seconds (Ctrl+C to stop)
  pwsh -File codex-jobs.ps1 -Show 1206-1530 # one job: brief, result, changed files (an ID prefix is enough)
  pwsh -File codex-jobs.ps1 -Clean 1206-1530  # remove a finished write job's worktree and branch
  pwsh -File codex-jobs.ps1 -Clean finished   # the same for every finished write job
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
  [Parameter(ParameterSetName = 'List')][int]$Last = 15,
  [Parameter(ParameterSetName = 'List')][switch]$Watch,
  [Parameter(ParameterSetName = 'List')][int]$Interval = 2,
  [Parameter(ParameterSetName = 'Show', Mandatory)][string]$Show,
  [Parameter(ParameterSetName = 'Clean', Mandatory)][string]$Clean
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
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
  $tokens = ($todays | Measure-Object -Property tokens -Sum).Sum
  $refused = @($todays | Where-Object { $_.status -eq 'refused' }).Count
  $width = 120
  try { $width = [Math]::Max(100, $Host.UI.RawUI.WindowSize.Width) } catch { }

  $r = $PSStyle.Reset; $b = $PSStyle.Bold; $dim = $PSStyle.Foreground.BrightBlack
  $lines = [System.Collections.Generic.List[string]]::new()
  $lines.Add("${b}Codex crew${r}  $dim$(Get-Date -Format 'HH:mm:ss')$r")
  $queuedN = @($jobs | Where-Object { $_.state -eq 'queued' }).Count
  $claude = Get-ClaudeUsage; $codex = Get-CodexUsage; $mode = Get-CrewMode $claude $codex $cfg
  $lines.Add(("Claude 5 h {0} (resets {1}), week {2}    Codex 5 h {3} (resets {4}), week {5}    Mode: {6}{7}{8}" -f `
        (Format-Pct $claude.fiveHour), (Format-At $claude.fiveHourResets), (Format-Pct $claude.weekly),
        (Format-Pct $codex.fiveHour), (Format-At $codex.fiveHourResets), (Format-Pct $codex.weekly), $b, $mode.mode, $r))
  $lines.Add(("Running {0}/{1}   Queued {2}   Hard tier today {3}/{4}   Jobs today {5}   Refused today {6}   Tokens today {7:N0}" -f `
        $running.Count, $cfg.maxConcurrent, $queuedN, $hard.Count, $cfg.hardPerDay, $todays.Count, $refused, [double]$tokens))
  $lines.Add('')
  $taskWidth = [Math]::Max(20, $width - 98)
  $hdr = (Format-Cell 'ID' 17) + (Format-Cell 'STATE' 9) + (Format-Cell 'TIER' 9) + (Format-Cell 'MODEL @ EFFORT' 22) +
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
           (Format-Cell $j.tier 9) + (Format-Cell "$($j.model) @ $($j.effort)" 22) + (Format-Cell $j.mode 14) +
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

function Remove-CrewWorktree($Job) {
  if ($Job.mode -ne 'write' -or -not $Job.worktree) { return "skip $($Job.id): not a worktree job" }
  if ($Job.state -in 'starting', 'running') { return "skip $($Job.id): still running" }
  if ($Job.cleaned) { return "skip $($Job.id): already cleaned" }
  if (Test-Path -LiteralPath $Job.worktree) { & git -C $Job.gitTop worktree remove --force $Job.worktree 2>&1 | Out-Null }
  & git -C $Job.gitTop worktree prune 2>&1 | Out-Null
  & git -C $Job.gitTop branch -D $Job.branch 2>&1 | Out-Null
  $f = Join-Path $Job.dir 'job.json'
  $raw = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -DateKind String
  $raw.cleaned = $true
  $raw | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $f -Encoding utf8
  return "cleaned $($Job.id): removed worktree and branch $($Job.branch) (patch and logs kept in $($Job.dir))"
}

switch ($PSCmdlet.ParameterSetName) {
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
