#Requires -Version 7.5
<#
.SYNOPSIS
  Shows Claude's and Codex's usage and the routing mode every session follows.

.EXAMPLE
  pwsh -File crew-usage.ps1
      Usage, mode, advice, queue and open handoff notes.
  pwsh -File crew-usage.ps1 -SetClaude5h 88 -Claude5hResets 2026-12-06T18:10:00Z -SetClaudeWeekly 40 -ClaudeWeeklyResets 2026-12-12T14:00:00Z
      Save Claude's numbers (desktop sessions read them from the app's usage card first).
  pwsh -File crew-usage.ps1 -Handoff "What is done, what is queued, what to review next" -Project sortpilot
      Save a handoff note for when Claude comes back after a reset.
  pwsh -File crew-usage.ps1 -CloseHandoffs
      Mark open handoff notes as picked up.
#>
[CmdletBinding()]
param(
  [Nullable[double]]$SetClaude5h,
  [string]$Claude5hResets,
  [Nullable[double]]$SetClaudeWeekly,
  [string]$ClaudeWeeklyResets,
  [string]$Handoff,
  [string]$Project = 'general',
  [switch]$CloseHandoffs
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
$cfg = Read-CrewConfig
$handoffDir = Join-Path $PSScriptRoot 'handoffs'

if ($null -ne $SetClaude5h -or $null -ne $SetClaudeWeekly) {
  $prev = Get-ClaudeUsage
  $h5 = if ($null -ne $SetClaude5h) { $SetClaude5h } else { $prev.fiveHour }
  $h5r = if ($Claude5hResets) { $Claude5hResets } else { $prev.fiveHourResets }
  $wk = if ($null -ne $SetClaudeWeekly) { $SetClaudeWeekly } else { $prev.weekly }
  $wkr = if ($ClaudeWeeklyResets) { $ClaudeWeeklyResets } else { $prev.weeklyResets }
  Save-ClaudeUsage $h5 $h5r $wk $wkr 'desktop app'
}
if ($Handoff) {
  New-Item -ItemType Directory -Force -Path $handoffDir | Out-Null
  $safe = ($Project -replace '[^\w.-]', '_')
  $file = Join-Path $handoffDir ("{0}-{1}.md" -f (Get-Date).ToString('yyyyMMdd-HHmm'), $safe)
  Set-Content -LiteralPath $file -Value "# Handoff: $Project ($((Get-Date).ToString('yyyy-MM-dd HH:mm')))`n`n$Handoff" -Encoding utf8
  Write-Output "Saved handoff note: $file"
}
if ($CloseHandoffs) {
  Get-ChildItem -LiteralPath $handoffDir -Filter '*.md' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.done.md' } |
    ForEach-Object { Rename-Item -LiteralPath $_.FullName -NewName ($_.BaseName + '.done.md'); Write-Output "Closed $($_.Name)" }
}

$claude = Get-ClaudeUsage
$codex = Get-CodexUsage
$oldReading = @($claude, $codex) | Where-Object { -not $_.asOf -or (Get-CrewUsageAge $_.asOf) -gt 5 }
if ($oldReading) {
  $wait = [Diagnostics.Stopwatch]::StartNew()
  $refreshPid = Start-CrewUsageRefresh
  do {
    if (-not (Test-CrewUsageRefreshing) -and (-not $refreshPid -or -not (Get-Process -Id $refreshPid -ErrorAction SilentlyContinue))) { break }
    Start-Sleep -Milliseconds 50
  } while ($wait.ElapsedMilliseconds -lt 7950)
  $claude = Get-ClaudeUsage; $codex = Get-CodexUsage
}
$refresh = Read-CrewUsageFile $script:UsageRefreshFile
$m = Get-CrewMode $claude $codex $cfg
$jobs = @(Read-CrewJobs)
$running = @($jobs | Where-Object { $_.provider -ne 'ollama' -and (Test-JobAlive $_) }).Count
$queued = @($jobs | Where-Object { $_.status -eq 'queued' }).Count
$models = Test-OllamaReady $cfg
$localState = if ($null -ne $models) { 'up' } else { 'down' }
$localModels = foreach ($tier in $cfg.tiers.PSObject.Properties.Value | Where-Object { $_.provider -eq 'ollama' }) {
  $availability = if ($null -eq $models) { 'unknown' } elseif ($tier.model -in $models) { 'present' } else { 'missing' }
  "$($tier.model) $availability"
}
if ($queued -and -not (Test-CrewDispatcherRunning)) { $null = Start-CrewDispatcher }
$staleClaude = (-not $claude.asOf) -or ((Get-CrewUsageAge $claude.asOf) -gt 15)

Write-Output ("Claude  5 h {0,-4} resets {1,-9}  {2} resets {3,-9}  [{4}{5}]" -f (Format-Pct $claude.fiveHour), (Format-At -When $claude.fiveHourResets),
  (Format-CrewWeek $claude $m.claudePace), (Format-At -When $claude.weeklyResets), $(if ($claude.source) { "$($claude.source), " }), (Format-CrewUsageAge $claude.asOf))
Write-Output ("Codex   5 h {0,-4} resets {1,-9}  {2} resets {3,-9}  [{4}{5}]" -f (Format-Pct $codex.fiveHour), (Format-At -When $codex.fiveHourResets),
  (Format-CrewWeek $codex $m.codexPace), (Format-At -When $codex.weeklyResets), $(if ($codex.source) { "$($codex.source), " }), (Format-CrewUsageAge $codex.asOf))
if ($codex.limitMarker -and ($null -eq $codex.fiveHour -or $null -eq $codex.weekly)) {
  Write-Output "Codex limit marker: $($codex.limitMarker.reason); until $(Format-At -When $codex.limitMarker.until)."
}
foreach ($plan in 'claude', 'codex') { if ($refresh.$plan.error) { Write-Output "Note: $($refresh.$plan.error)" } }
if ($staleClaude) { Write-Output 'Note: Claude''s reading is missing or old. In the desktop app, use get_usage and -SetClaude5h as a fallback.' }
Write-Output "Local   Ollama $localState; $(if ($localModels) { $localModels -join ', ' } else { 'no local tiers configured' })"
Write-Output "Mode:    $($m.mode)"
Write-Output "Advice:  Prefer local models for suitable work, then Codex. Claude plans and reviews. $($m.advice)"
if ($m.codexOut) { Write-Output "Codex is usable again at $(Format-At -When $m.codexResets). Eligible local jobs can start before then." }
Write-Output "Queue:   $running Codex running (limit $($cfg.maxConcurrent)), $queued queued"
$open = @(Get-ChildItem -LiteralPath $handoffDir -Filter '*.md' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.done.md' } | Sort-Object Name)
if ($open.Count) { Write-Output "Open handoff notes (read them, then -CloseHandoffs):"; $open | ForEach-Object { Write-Output "  $($_.FullName)" } }
