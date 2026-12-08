#Requires -Version 7.5
[CmdletBinding(DefaultParameterSetName = 'Summary')]
param(
  [string]$Since = '7d',
  [Parameter(ParameterSetName = 'Job', Mandatory)][string]$Job,
  [Parameter(ParameterSetName = 'Scorecard', Mandatory)][switch]$Scorecard,
  [Parameter(ParameterSetName = 'Weekly', Mandatory)][switch]$Weekly,
  [Parameter(ParameterSetName = 'Export', Mandatory)][string]$Export,
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-analyze-lib.ps1')
$report = Get-CrewAnalyticsReport $PSCmdlet.ParameterSetName $Since $Job $Export
if ($Weekly -and -not $Json) { Format-CrewWeeklyAnalytics $report $Since }
else { $report | ConvertTo-Json -Depth 16 -Compress:$Json }
