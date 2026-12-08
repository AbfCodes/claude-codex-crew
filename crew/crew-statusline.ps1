#Requires -Version 7.5
# Claude Code status line (terminal sessions). Claude Code sends session JSON on stdin,
# including the plan's rate limits; this saves Claude's usage for the crew's routing and
# prints one line: Claude and Codex usage, the routing mode and the Codex queue.
$ErrorActionPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
try {
  $in = [Console]::In.ReadToEnd() | ConvertFrom-Json
  $rl = $in.rate_limits
  if ($rl -and ($rl.five_hour -or $rl.seven_day)) {
    Save-ClaudeUsage $rl.five_hour.used_percentage (ConvertFrom-Epoch $rl.five_hour.resets_at) `
                     $rl.seven_day.used_percentage (ConvertFrom-Epoch $rl.seven_day.resets_at) 'status line'
  }
} catch { }
$cfg = Read-CrewConfig
$claude = Get-ClaudeUsage
$codex = Get-CodexUsage
$m = Get-CrewMode $claude $codex $cfg
$jobs = @(Read-CrewJobs)
$running = @($jobs | Where-Object { Test-JobAlive $_ }).Count
$queued = @($jobs | Where-Object { $_.status -eq 'queued' }).Count
if ($queued -and -not (Test-CrewDispatcherRunning)) { $null = Start-CrewDispatcher }
$mode = if ($m.codexOut) { "$($m.mode) until $(Format-At -When $m.codexResets)" } else { $m.mode }
"Claude 5h {0} wk {1} | Codex 5h {2} wk {3} | {4} | Crew jobs {5} running, {6} queued" -f `
  (Format-Pct $claude.fiveHour), (Format-Pct $claude.weekly), (Format-Pct $codex.fiveHour), (Format-Pct $codex.weekly), $mode, $running, $queued
