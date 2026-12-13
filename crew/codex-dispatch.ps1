#Requires -Version 7.5
<#
.SYNOPSIS
  Background dispatcher: starts eligible queued jobs when their provider has room,
  oldest first. codex-task.ps1 starts it on demand; only one runs at a
  time, and it exits after the queue has been empty for a while (crew.json).
  Its log is dispatcher.log next to this script.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')
try { $lock = Enter-CrewLock -Name 'dispatcher' -TimeoutMs 0 }
catch [TimeoutException] { exit 0 }   # another dispatcher is already running
$logFile = Join-Path $PSScriptRoot 'dispatcher.log'
function Write-DispatchLog([string]$Text) {
  Write-CrewLog $logFile $Text
}

try {
  $envFile = Join-Path $PSScriptRoot 'dispatcher-env.json'
  if (Test-Path -LiteralPath $envFile) {
    $snapshot = Get-Content -LiteralPath $envFile -Raw | ConvertFrom-Json -AsHashtable -DateKind String
    foreach ($key in 'PATH', 'HOME', 'CODEX_HOME', 'CLAUDE_CONFIG_DIR', 'OLLAMA_HOST') {
      if ($snapshot.Contains($key)) { [Environment]::SetEnvironmentVariable($key, $snapshot[$key]) }
    }
  }
  Write-DispatchLog "dispatcher started (pid $PID)"
  $runner = Join-Path $PSScriptRoot 'codex-task.ps1'
  $pwsh = Get-PwshPath
  $idleSince = Get-Date
  $lastNote = ''
  while ($true) {
    $cfg = Read-CrewConfig
    $jobs = @(Read-CrewJobs)
    $queued = @($jobs | Where-Object { $_.status -eq 'queued' } | Sort-Object { $_.queuedAt })
    if ($queued.Count -eq 0) {
      if (((Get-Date) - $idleSince).TotalMinutes -ge [double]$cfg.dispatcherIdleExitMin) { Write-DispatchLog 'queue empty, exiting'; break }
      Start-Sleep -Seconds $cfg.dispatcherPollSeconds; continue
    }
    $idleSince = Get-Date
    $running = @($jobs | Where-Object { Test-JobAlive $_ })
    $free = @{
      codex = [int]$cfg.maxConcurrent - @($running | Where-Object { $_.provider -ne 'ollama' }).Count
      ollama = [int]$cfg.maxLocalConcurrent - @($running | Where-Object { $_.provider -eq 'ollama' }).Count
    }
    $codex = Get-CodexUsage
    $codexOut = Test-CodexLimited $codex $cfg
    $codexSaver = Test-CodexSaver $codex $cfg
    $ollamaReady = $null
    foreach ($q in $queued) {
      $requested = if ($q.requestedTier) { $q.requestedTier } elseif ($q.fallbackFrom) { $q.fallbackFrom } else { $q.tier }
      $routing = Get-CrewWorkerTier $cfg $requested $q.mode ([bool]$q.noLocal) $codexSaver $codexOut -GitTop $q.gitTop -AllowedPatterns $q.allowedFiles
      $provider = Get-CrewTierProvider $cfg $routing.tier
      $fallback = $routing.localTier
      if (($provider -eq 'ollama' -or $fallback) -and $null -eq $ollamaReady) {
        $localModels = Test-OllamaReady $cfg
        $ollamaReady = $null -ne $localModels
      }
      if ($fallback -and $ollamaReady -and (Test-CrewLocalWorker $cfg.tiers.$fallback $localModels $q.mode)) { $provider = 'ollama' }
      if ($free[$provider] -le 0) { continue }
      if ($provider -eq 'ollama' -and -not $ollamaReady) { continue }
      if ($provider -eq 'codex' -and $codexOut) { continue }
      if ($IsWindows) {
        $launch = Get-CrewHeadlessLaunch -Pwsh $pwsh -ScriptPath $runner -ScriptArgs @('-RunQueued', $q.id)
        Start-Process -FilePath $launch.FilePath -ArgumentList $launch.ArgumentList | Out-Null
      }
      else { Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-File', "`"$runner`"", '-RunQueued', $q.id) | Out-Null }
      $free[$provider]--
      Write-DispatchLog "started queued job $($q.id) '$($q.name)'"
      $lastNote = ''
    }
    if ($codexOut) {
      $resetAt = Get-CodexResetTime -Codex $codex -Cfg $cfg
      if ($resetAt -ne $lastNote) {
        Write-DispatchLog -Text "waiting on Codex jobs: usage limit until $(Format-At -When $resetAt)"
        $lastNote = $resetAt
      }
    }
    $pollSeconds = if ($codexOut) { $cfg.dispatcherLimitedPollSeconds } else { $cfg.dispatcherPollSeconds }
    Start-Sleep -Seconds $pollSeconds
  }
}
finally { Exit-CrewLock -Stream $lock }
