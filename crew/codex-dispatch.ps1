#Requires -Version 7.5
<#
.SYNOPSIS
  Background dispatcher: starts eligible queued jobs when their provider has room,
  oldest first. codex-task.ps1 starts it on demand; only one runs at a
  time, and it exits after the queue has been empty for a while (crew.json).
  Its log is dispatcher.log next to this script.
#>
$ErrorActionPreference = 'Stop'
$envFile = Join-Path $PSScriptRoot 'dispatcher-env.json'
if (Test-Path -LiteralPath $envFile) {
  $snapshot = Get-Content -LiteralPath $envFile -Raw | ConvertFrom-Json -AsHashtable -DateKind String
  foreach ($key in 'PATH', 'HOME', 'CODEX_HOME', 'CLAUDE_CONFIG_DIR', 'OLLAMA_HOST') {
    if ($snapshot.Contains($key)) { [Environment]::SetEnvironmentVariable($key, $snapshot[$key]) }
  }
}
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
$logFile = Join-Path $PSScriptRoot 'dispatcher.log'
function Write-DispatchLog([string]$Text) {
  $maxKB = (Read-CrewConfig).dispatcherLogMaxKB
  if ($null -eq $maxKB) { $maxKB = 256 }
  if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -gt ([double]$maxKB * 1KB)) {
    Move-Item -LiteralPath $logFile -Destination "$logFile.1" -Force
  }
  Add-Content -LiteralPath $logFile -Value "$((Get-Date).ToString('s'))  $Text" -Encoding utf8
}

try { $lock = Enter-CrewLock 'dispatcher' 0 }
catch [TimeoutException] { exit 0 }   # another dispatcher is already running
try {
  Write-DispatchLog "dispatcher started (pid $PID)"
  $runner = Join-Path $PSScriptRoot 'codex-task.ps1'
  $pwsh = Get-PwshPath
  $window = @{}
  if ($IsWindows) { $window.WindowStyle = 'Hidden' }
  $idleSince = Get-Date
  $lastNote = ''
  while ($true) {
    $cfg = Read-CrewConfig
    $jobs = @(Read-CrewJobs)
    $queued = @($jobs | Where-Object { $_.status -eq 'queued' } | Sort-Object { $_.queuedAt })
    if ($queued.Count -eq 0) {
      if (((Get-Date) - $idleSince).TotalMinutes -ge [double]$cfg.dispatcherIdleExitMin) { Write-DispatchLog 'queue empty, exiting'; break }
      Start-Sleep -Seconds 30; continue
    }
    $idleSince = Get-Date
    $running = @($jobs | Where-Object { Test-JobAlive $_ })
    $free = @{
      codex = [int]$cfg.maxConcurrent - @($running | Where-Object { $_.provider -ne 'ollama' }).Count
      ollama = [int]$cfg.maxLocalConcurrent - @($running | Where-Object { $_.provider -eq 'ollama' }).Count
    }
    $codex = Get-CodexUsage
    $codexOut = Test-CodexLimited $codex $cfg
    $ollamaReady = $null
    foreach ($q in $queued) {
      $provider = Get-CrewTierProvider $cfg $q.tier
      $fallback = if ($provider -eq 'codex') { Get-CrewLocalFallback $cfg $q.tier $q.mode $codex $codexOut }
      if (($provider -eq 'ollama' -or $fallback) -and $null -eq $ollamaReady) {
        $ollamaReady = $null -ne (Test-OllamaReady $cfg)
      }
      if ($fallback -and $ollamaReady) { $provider = 'ollama' }
      if ($free[$provider] -le 0) { continue }
      if ($provider -eq 'ollama' -and -not $ollamaReady) { continue }
      if ($provider -eq 'codex' -and $codexOut) { continue }
      Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-File', "`"$runner`"", '-RunQueued', $q.id) @window | Out-Null
      $free[$provider]--
      Write-DispatchLog "started queued job $($q.id) '$($q.name)'"
      $lastNote = ''
    }
    if ($codexOut) {
      $note = "waiting on Codex jobs: usage limit until $(Format-At (Get-CodexResetTime $codex $cfg))"
      if ($note -ne $lastNote) { Write-DispatchLog $note; $lastNote = $note }
    }
    Start-Sleep -Seconds 30
  }
}
finally { Exit-CrewLock $lock }
