# Write one telemetry snapshot. The runner starts this in the background so a job never waits for probes.
param(
  [Parameter(Mandatory)][ValidateSet('system', 'network')][string]$Snapshot,
  [Parameter(Mandatory)][string]$Reason,
  [string]$JobId,
  [string]$RepoPath
)
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
if ($Snapshot -eq 'system') { Write-CrewSystemSnapshot -Reason $Reason -JobId $JobId -RepoPath $RepoPath }
else { Write-CrewNetworkSnapshot -Reason $Reason -JobId $JobId }
