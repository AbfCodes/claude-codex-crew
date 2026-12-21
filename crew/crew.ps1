#Requires -Version 7.5
param([string]$Command)

$commands = @{
  status = 'crew-usage.ps1'
  jobs = 'codex-jobs.ps1'
  run = 'codex-task.ps1'
  show = 'codex-jobs.ps1'
  cancel = 'codex-jobs.ps1'
  clean = 'codex-jobs.ps1'
  prune = 'codex-jobs.ps1'
  usage = 'crew-usage.ps1'
  doctor = 'crew-doctor.ps1'
  init = 'crew-init.ps1'
  dashboard = 'crew-dashboard.ps1'
  app = 'crew-app.ps1'
  verdict = 'codex-jobs.ps1'
  analyze = 'crew-analyze.ps1'
}

if ($Command -eq 'version') {
  (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'crew.json') -Raw | ConvertFrom-Json -ErrorAction Stop).version
  exit 0
}
if ($Command -and $commands.ContainsKey($Command)) {
  [object[]]$forward = if ($Command -in 'show', 'cancel', 'clean', 'prune', 'verdict') { @("-$Command") + $args } else { $args }
  $pwsh = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
  & $pwsh -NoProfile -File (Join-Path $PSScriptRoot $commands[$Command]) @forward
  exit $LASTEXITCODE
}

if ($Command -and $Command -ne 'help') { Write-Output -InputObject "Unknown subcommand: $Command" }
Write-Output -InputObject @'
Usage: crew <subcommand> [args]
  status                  Show usage, routing and queue status
  jobs [-Watch]           List jobs or watch the live board
  run <runner args>       Start or queue a job
  show <id>               Show a job's details
  cancel <id>             Cancel a queued job
  clean <id|finished>     Clean up job worktrees
  prune [-DryRun]         Prune old finished jobs
  usage [args]            Show usage or update readings and handoffs
  doctor [-Fix]           Diagnose the installation or apply safe fixes
  init [-Path <repo>] [-Force]  Create a starter .crew.json in the git root
  dashboard [-Open]       Start the local dashboard
  app [-Stop]             Open or stop the Control Room
  verdict <id> -Result r  Record a review verdict (accepted, accepted-with-fixes, rejected)
  analyze [args]          Timings, slow-job causes, -Job, -Scorecard, -Weekly, -Export
  version                 Print the installed version
  help                    Show this help
'@
if ($Command -and $Command -ne 'help') { exit 4 }
exit 0
