#Requires -Version 7.5
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')

$actions = @()
$removed = @(Remove-CrewStaleLock)
if ($removed.Count) { $actions += 'removed stale locks: ' + ($removed -join ', ') }
$null = Start-CrewUsageRefresh
try {
  if (-not (Test-CrewDispatcherRunning) -and (Read-CrewJobs | Where-Object { $_.status -eq 'queued' } | Select-Object -First 1)) {
    if ((Start-CrewDispatcher -KeepEnvironment) -eq 'started') { $actions += 'started dispatcher' }
  }
} finally {
  if ($actions.Count) { Write-CrewLog (Join-Path $PSScriptRoot 'heartbeat.log') ($actions -join '; ') }
  try {
    $cfg = Read-CrewConfig
    Remove-CrewTelemetryExpired $cfg
    Write-CrewSystemSnapshot -Reason 'heartbeat' -Cfg $cfg
    Write-CrewNetworkSnapshot -Reason 'heartbeat' -Cfg $cfg
  } catch { }
}
