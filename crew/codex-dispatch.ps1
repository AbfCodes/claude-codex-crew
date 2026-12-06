#Requires -Version 7.5
<#
.SYNOPSIS
  Background dispatcher: starts queued Codex jobs when a slot is free and Codex is under
  its usage limit, oldest first. codex-task.ps1 starts it on demand; only one runs at a
  time, and it exits after the queue has been empty for a while (crew.json).
  Its log is dispatcher.log next to this script.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
$logFile = Join-Path $PSScriptRoot 'dispatcher.log'
function Write-DispatchLog([string]$Text) { Add-Content -LiteralPath $logFile -Value "$((Get-Date).ToString('s'))  $Text" -Encoding utf8 }

$mutex = [System.Threading.Mutex]::new($false, 'Local\codex-crew-dispatcher')
if (-not $mutex.WaitOne(0)) { exit 0 }   # another dispatcher is already running
try {
  Write-DispatchLog "dispatcher started (pid $PID)"
  $runner = Join-Path $PSScriptRoot 'codex-task.ps1'
  $pwsh = Join-Path $PSHOME 'pwsh.exe'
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
      Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-File', "`"$runner`"", '-RunQueued', $q.id) -WindowStyle Hidden | Out-Null
      Write-DispatchLog "started queued job $($q.id) '$($q.name)'"
      $lastNote = ''
    }
    Start-Sleep -Seconds 30
  }
}
finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
