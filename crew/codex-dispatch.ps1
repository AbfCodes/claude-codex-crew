#Requires -Version 7.5
<#
.SYNOPSIS
  Background dispatcher: starts queued Codex jobs when a slot is free and Codex is under
  its usage limit, oldest first. codex-task.ps1 starts it on demand; only one runs at a
  time, and it exits after the queue has been empty for a while (crew.json).
  Its log is dispatcher.log next to this script.
#>
$ErrorActionPreference = 'Stop'
$envFile = Join-Path $PSScriptRoot 'dispatcher-env.json'
if (Test-Path -LiteralPath $envFile) {
  $snapshot = Get-Content -LiteralPath $envFile -Raw | ConvertFrom-Json -AsHashtable -DateKind String
  foreach ($key in 'PATH', 'HOME', 'CODEX_HOME', 'CLAUDE_CONFIG_DIR') {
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
    $codex = Get-CodexUsage
    if (Test-CodexLimited $codex $cfg) {
      $note = "waiting: Codex is at its limit until $(Format-At (Get-CodexResetTime $codex $cfg)), $($queued.Count) queued"
      if ($note -ne $lastNote) { Write-DispatchLog $note; $lastNote = $note }
      Start-Sleep -Seconds 60; continue
    }
    $free = [int]$cfg.maxConcurrent - @($jobs | Where-Object { Test-JobAlive $_ }).Count
    foreach ($q in ($queued | Select-Object -First ([Math]::Max(0, $free)))) {
      Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-File', "`"$runner`"", '-RunQueued', $q.id) @window | Out-Null
      Write-DispatchLog "started queued job $($q.id) '$($q.name)'"
      $lastNote = ''
    }
    Start-Sleep -Seconds 30
  }
}
finally { Exit-CrewLock $lock }
