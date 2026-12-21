#Requires -Version 7.5
<#
.SYNOPSIS
  Serve a read-only view of the crew on this computer.

.PARAMETER Port
  Local HTTP port. Defaults to 4777.

.PARAMETER Open
  Open the Control Room in the default browser after starting it.

.PARAMETER BindAddress
  Loopback address: 127.0.0.1 (default), localhost, or ::1. localhost uses IPv4.

.EXAMPLE
  pwsh -NoProfile -File crew-dashboard.ps1 -Open
#>
[CmdletBinding()]
param(
  [ValidateRange(1, 65535)][int]$Port = 4777,
  [switch]$Open,
  [string]$BindAddress = '127.0.0.1'
)

. (Join-Path $PSScriptRoot 'crew-lib.ps1')
. (Join-Path $PSScriptRoot 'crew-analyze-lib.ps1')
. (Join-Path $PSScriptRoot 'crew-review-lib.ps1')

$script:DashboardHeartbeat = 'unknown'
$script:DashboardHeartbeatChecked = $null
$script:DashboardBuild = Get-CrewControlRoomBuild
$script:CrewApplyEnabled = $false

function Get-CrewDashboardHeartbeat {
  if (-not $IsWindows) { return 'unknown' }
  $now = [Environment]::TickCount64
  if ($null -eq $script:DashboardHeartbeatChecked -or $now - $script:DashboardHeartbeatChecked -ge 60000) {
    $script:DashboardHeartbeatChecked = $now
    $PSNativeCommandUseErrorActionPreference = $false
    $scheduler = Get-Command schtasks.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($scheduler) {
      & $scheduler.Source /Query /TN codex-crew-heartbeat 2>$null | Out-Null
      $script:DashboardHeartbeat = if ($LASTEXITCODE -eq 0) { 'registered' } else { 'not registered' }
    }
  }
  return $script:DashboardHeartbeat
}

function Read-CrewDashboardText([string]$Path, [int]$Limit = 20000, [switch]$Tail, [ref]$Truncated, [ref]$PatchHash) {
  $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
  if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
  try {
    $stream = [IO.File]::Open($item.FullName, 'Open', 'Read', ('ReadWrite, Delete' -as [IO.FileShare]))
    try {
      if ($PatchHash) {
        $digest = [Security.Cryptography.IncrementalHash]::CreateHash('SHA256')
        $preview = [IO.MemoryStream]::new()
        try {
          $buffer = [byte[]]::new(64KB)
          while ($preview.Length -le 5MB -and ($count = $stream.Read($buffer, 0, $buffer.Length))) {
            $digest.AppendData($buffer, 0, $count)
            if ($preview.Length -le 5MB) { $preview.Write($buffer, 0, $count) }
          }
          if ($preview.Length -gt 5MB) { $Truncated.Value = $true; return '' }
          $raw = [Text.UTF8Encoding]::new($false, $true).GetString($preview.ToArray())
          $text = Protect-CrewControlRoomText $raw
          $Truncated.Value = $raw.Length -gt $Limit -or $text.Length -gt $Limit
          if (-not $Truncated.Value -and $raw -ceq $text) { $PatchHash.Value = [Convert]::ToHexStringLower($digest.GetHashAndReset()) }
          return $text.Substring(0, [Math]::Min($text.Length, $Limit))
        } finally { $digest.Dispose(); $preview.Dispose() }
      }
      $reader = [IO.StreamReader]::new($stream)
      try { $text = Protect-CrewControlRoomText $reader.ReadToEnd() } finally { $reader.Dispose() }
      if ($Truncated) { $Truncated.Value = $text.Length -gt $Limit }
      if ($text.Length -le $Limit) { return $text }
      if (-not $Tail) { return $text.Substring(0, $Limit) }
      $start = $text.Length - $Limit
      if ($text[$start - 1] -ne "`n") {
        $lineEnd = $text.IndexOf("`n", $start)
        if ($lineEnd -lt 0) { return '' }
        $start = $lineEnd + 1
      }
      return $text.Substring($start)
    } finally { $stream.Dispose() }
  } catch [IO.IOException] { }
}

function Read-CrewDashboardSample([string]$Stream, [int]$Lines, [long]$Cutoff = 0) {
  $dir = Join-Path $script:CrewDir 'telemetry'
  $firstDay = if ($Cutoff) { [DateTimeOffset]::FromUnixTimeMilliseconds($Cutoff).UtcDateTime.ToString('yyyyMMdd') }
  foreach ($file in Get-ChildItem -LiteralPath $dir -File -Filter "$Stream-*.jsonl" -ErrorAction SilentlyContinue |
      Where-Object { $_.BaseName -match "^$Stream-[0-9]{8}$" -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
      Sort-Object Name -Descending) {
    if ($Cutoff -and $file.BaseName.Substring($Stream.Length + 1) -lt $firstDay) { break }
    $count = $Lines
    do {
      $linesRead = @(Get-Content -LiteralPath $file.FullName -Tail $count -ErrorAction SilentlyContinue)
      $samples = @(foreach ($line in $linesRead) {
        try { ConvertFrom-Json -InputObject $line -AsHashtable -ErrorAction Stop } catch { }
      })
      if (-not $Cutoff -or $linesRead.Count -lt $count -or ($samples.Count -and $samples[0].ts -lt $Cutoff)) { break }
      $count *= 2
    } while ($true)
    foreach ($sample in $samples) { if ($sample.ts -ge $Cutoff) { $sample } }
    if (-not $Cutoff) { break }
  }
}

function ConvertTo-CrewComputer($Sample) {
  if (-not $Sample) { return }
  $disk = @($Sample.diskFreeGB.crew, $Sample.diskFreeGB.repo) | Where-Object { $null -ne $_ } | Measure-Object -Minimum
  return @{ ts = $Sample.ts; cpuPct = $Sample.cpuPct; ramUsedMB = $Sample.ramUsedMB; ramTotalMB = $Sample.ramTotalMB
    gpuUtilPct = $Sample.gpu.utilPct; vramUsedMB = $Sample.gpu.vramUsedMB; vramTotalMB = $Sample.gpu.vramTotalMB; gpuTempC = $Sample.gpu.tempC
    diskFreeGB = $disk.Minimum; onAC = $Sample.power.onAC; batteryPct = $Sample.power.batteryPct }
}

function ConvertTo-CrewDashboardJob($Record, [string]$ProjectId, [DateTimeOffset]$Now, [switch]$IncludeGuard, [bool]$ApplyEnabled = $script:CrewApplyEnabled) {
  $job = $Record | Select-Object -Property id, name, session, status, provider, tier, fallbackFrom, model, effort, mode, reason,
    routingReason, started, ended, durationSec, tokens, filesChanged, patch, worktree, gitTop, cleaned, outOfScope, bomStripped, allowedFiles,
    category, queuedAt, exitCode, branch, linesAdded, linesRemoved
  $job.provider ??= 'codex' # Jobs from before local workers existed did not record one.
  $startTs = ConvertTo-CrewAnalyticsTimestamp $Record.started
  $endTs = ConvertTo-CrewAnalyticsTimestamp $Record.ended
  if ($job.status -in 'starting', 'running') {
    if (Test-JobAlive -Job $Record) {
      if ($startTs -and $null -eq $job.durationSec) { $job.durationSec = [int](($Now.ToUnixTimeMilliseconds() - $startTs) / 1000) }
    } else { $job.status = 'lost'; $endTs = $endTs ?? $startTs }
  }
  if ($job.status -eq 'canceled') { $job.status = 'cancelled' }
  $hasPatch = $ApplyEnabled -and $job.mode -eq 'write' -and $job.status -eq 'done' -and (Test-Path -LiteralPath (Join-Path $Record.dir 'changes.patch'))
  $needsReview = $job.mode -eq 'write' -and $job.status -eq 'done' -and -not $job.cleaned -and (Test-Path -LiteralPath (Join-Path $Record.dir 'changes.patch'))
  foreach ($field in 'name', 'reason', 'routingReason') { $job.$field = Protect-CrewControlRoomText $job.$field }
  $extra = @{ projectId = $ProjectId; startTs = $startTs; endTs = $endTs; queuedTs = $Record.telemetry.queuedTs ?? (ConvertTo-CrewAnalyticsTimestamp $Record.queuedAt)
    needsReview = $needsReview; hasPatch = $hasPatch; verdict = $(if ($Record.verdict) { @{ result = $Record.verdict.result; reason = Protect-CrewControlRoomText $Record.verdict.reason
      testsPassed = $Record.verdict.testsPassed; ts = ConvertTo-CrewAnalyticsTimestamp $Record.verdict.ts } }) }
  if ($IncludeGuard) {
    foreach ($field in 'encodingBroken', 'blockedSecrets', 'largeDeletes') { $extra[$field] = $Record.$field }
    if ($job.status -in 'running', 'starting') { $extra.phase = 'worker_run'; $extra.phaseStartedTs = $null }
    if ($job.status -eq 'queued') { $extra.queuePosition = $null; $extra.waitingFor = 'other'; $extra.expectedStartTs = $null }
  }
  $job | Add-Member -NotePropertyMembers $extra -PassThru
}

function Get-CrewDashboardRun([string]$JobId, $Records) {
  $dir = Join-Path $script:RunsDir $JobId
  $record = $Records | Where-Object { $_.id -ceq $JobId -and $_.dir -ceq $dir } | Select-Object -First 1
  $run = Get-Item -LiteralPath $dir -ErrorAction SilentlyContinue
  $root = Get-Item -LiteralPath $script:RunsDir -ErrorAction SilentlyContinue
  if ($record -and $run -and $root -and -not (($run.Attributes -bor $root.Attributes) -band [IO.FileAttributes]::ReparsePoint)) { $record }
}

function Get-CrewDashboardJob([string]$JobId) {
  $script:CrewApplyEnabled = Test-CrewApplyEnabled (Read-CrewConfig)
  $records = @(Read-CrewJobs); $record = Get-CrewDashboardRun $JobId $records
  if (-not $record) { throw [Collections.Generic.KeyNotFoundException]::new() }
  $model = Get-CrewProjectModel $records
  $analysis = Get-CrewJobAnalysis $JobId; $statistics = $analysis.job; $analysis.Remove('job')
  $patchTruncated = $false
  $patchHash = $null; $patchPath = Join-Path $record.dir 'changes.patch'
  $patch = Read-CrewDashboardText $patchPath -Limit 200000 -Truncated ([ref]$patchTruncated) -PatchHash ([ref]$patchHash)
  $savedFiles = @(foreach ($name in 'apply-journal', 'apply-undo') {
    $saved = Join-Path $record.dir $name
    if (Get-Item -LiteralPath $saved -Force -ErrorAction SilentlyContinue) { "An earlier version left saved files in $saved; nothing will be done with them." }
  })
  $projectId = $model.jobs[$JobId] ?? 'unassigned'
  $median = if ($statistics.model -and $statistics.tokensPerSec) {
    ((Get-CrewDashboardAnalytics -Since '7d' -ProjectId $projectId).tokensPerSec | Where-Object model -ceq $statistics.model | Select-Object -First 1).median
  }
  $slowCauses = @(Get-CrewSlowCause -Job $statistics -ModelMedian $median -System $analysis.system -Network $analysis.network -Cfg (Read-CrewConfig))
  return @{ job = ConvertTo-CrewDashboardJob -Record $record -ProjectId $projectId -Now ([DateTimeOffset]::Now)
    brief = Read-CrewDashboardText (Join-Path $record.dir 'brief.md'); result = Read-CrewDashboardText (Join-Path $record.dir 'result.md')
    patch = $patch; patchHash = $patchHash; patchPath = $patchPath; patchTruncated = $patchTruncated; savedFiles = $savedFiles; log = Read-CrewDashboardText (Join-Path $record.dir 'log.txt') -Tail
    errors = Read-CrewDashboardText (Join-Path $record.dir 'stderr.txt') -Tail; analysis = Protect-CrewControlRoomValue $analysis; slowCauses = $slowCauses }
}

function Get-CrewDashboardUsage($Usage, $Pace, $Attempt) {
  $age = Get-CrewUsageAge $Usage.asOf
  return @{
    fiveHour = $Usage.fiveHour; fiveHourResets = $Usage.fiveHourResets
    weekly = $Usage.weekly; weeklyResets = $Usage.weeklyResets; pace = $Pace
    asOfTs = $(if ($Usage.asOf) { ([DateTimeOffset]$Usage.asOf).ToUnixTimeMilliseconds() })
    ageMinutes = if ($null -ne $age) { [int][math]::Floor($age) }; source = $Usage.source
    stale = $null -eq $age -or $age -gt 15; error = $Attempt.error
    limitedUntil = $Usage.limitedUntil
  }
}

function Test-CrewDashboardUsageRefreshing {
  if (Test-CrewUsageRefreshing) { return $true }
  return [bool]($script:UsageRefreshPid -and (Get-Process -Id $script:UsageRefreshPid -ErrorAction SilentlyContinue))
}

function Start-CrewDashboardUsageRefresh([int]$Interval) {
  if (-not $script:LastStatePoll -or [Environment]::TickCount64 - $script:LastStatePoll -ge 30000 -or (Test-CrewDashboardUsageRefreshing)) { return $false }
  $script:UsageRefreshPid = Start-CrewUsageRefresh -Minutes $Interval
  return [bool]$script:UsageRefreshPid
}

function Set-CrewDashboardPhase($Jobs) {
  $order = 'lock_wait', 'routing', 'model_ensure', 'prompt_build', 'worktree_create', 'worker_run', 'collect', 'guard_check', 'patch_write'
  $pending = @{}
  $oldest = [long]::MaxValue
  foreach ($job in $Jobs) {
    if (-not $job.startTs) { continue }
    $pending[$job.id] = $job
    $oldest = [Math]::Min($oldest, [long]$job.startTs)
  }
  if (-not $pending.Count) { return }
  $firstDay = [DateTimeOffset]::FromUnixTimeMilliseconds($oldest).UtcDateTime.ToString('yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
  foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:CrewDir 'telemetry') -File -Filter 'events-*.jsonl' -ErrorAction SilentlyContinue |
      Where-Object { $_.BaseName -match '^events-[0-9]{8}$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } | Sort-Object Name -Descending) {
    if ($file.BaseName.Substring(7) -lt $firstDay) { break }
    $count = 128
    do {
      $lines = @(Get-Content -LiteralPath $file.FullName -Tail $count -ErrorAction SilentlyContinue)
      for ($index = $lines.Count - 1; $index -ge 0; $index--) {
        if ($lines[$index] -notmatch '"type"\s*:\s*"phase\.end"' -or $lines[$index] -notmatch '"jobId"\s*:\s*"([^"\\]+)"') { continue }
        $job = $pending[$Matches[1]]
        if (-not $job) { continue }
        try { $entry = ConvertFrom-Json -InputObject $lines[$index] -AsHashtable -ErrorAction Stop } catch { continue }
        if ($entry.ts -lt $job.startTs) { continue }
        $phaseIndex = [array]::IndexOf($order, $entry.name)
        if ($phaseIndex -ge 0 -and $phaseIndex + 1 -lt $order.Count) {
          $job.phase = $order[$phaseIndex + 1]
          $job.phaseStartedTs = $entry.ts
        }
        $pending.Remove($job.id)
        if (-not $pending.Count) { return }
      }
      if ($lines.Count -lt $count -or ($lines[0] -match '"ts"\s*:\s*(\d+)' -and [long]$Matches[1] -lt $oldest)) { break }
      $count *= 2
    } while ($true)
  }
}

function Get-CrewDashboardLane($Jobs, $Typical, $Limits, $Mode, [long]$NowTs, [bool]$LocalUp) {
  foreach ($provider in 'codex', 'ollama') {
    $slots = if ($provider -eq 'codex') { $Limits.maxConcurrent } else { $Limits.maxLocalConcurrent }
    $running = @($Jobs | Where-Object { $_.provider -eq $provider -and $_.status -eq 'running' })
    $starting = @($Jobs | Where-Object { $_.provider -eq $provider -and $_.status -eq 'starting' })
    $queued = @($Jobs | Where-Object { $_.provider -eq $provider -and $_.status -eq 'queued' } | Sort-Object { $_.queuedAt })
    $available = [Collections.Generic.List[long]]::new()
    $active = $running + $starting
    for ($slot = $active.Count; $slot -lt $slots; $slot++) { $available.Add($NowTs) }
    foreach ($job in $active) {
      if ($job.tier -and $Typical[$job.tier] -gt 0 -and $job.startTs -and $active.Count -le $slots) {
        $available.Add($NowTs + [long][Math]::Max(60000, $Typical[$job.tier] - [Math]::Max(0, $NowTs - $job.startTs)))
      }
    }
    $reset = if ($provider -eq 'codex') { ConvertTo-CrewAnalyticsTimestamp $Mode.codexResets }
    for ($index = 0; $index -lt $queued.Count; $index++) {
      $job = $queued[$index]
      $job.queuePosition = $index + 1
      $job.waitingFor = if ($job.reason -like 'job * is already editing *') { 'repository' }
        elseif ($provider -eq 'codex' -and ($Mode.codexOut -or $Mode.mode -in 'codex-out', 'both-low' -or $job.reason -like 'Codex *usage limit*')) { 'codex-reset' }
        elseif ($provider -eq 'ollama' -and (-not $LocalUp -or $job.reason -like 'Ollama is not ready*')) { 'local-ai' }
        elseif ($job.reason -match '\b(?:Codex|local) jobs are already running\b') { 'slot' }
        else { 'other' }
      $job.expectedStartTs = $null
      if ($job.waitingFor -eq 'codex-reset' -and $reset -ge $NowTs) { $job.expectedStartTs = $reset }
      if ($job.waitingFor -ne 'slot' -or -not $available.Count) { continue }
      $available.Sort()
      if ($available.Count -lt $slots -and $available[0] -gt $NowTs) { continue }
      $job.expectedStartTs = $available[0]
      $available.RemoveAt(0)
      if ($job.tier -and $Typical[$job.tier] -gt 0) { $available.Add($job.expectedStartTs + [long]$Typical[$job.tier]) }
    }
    @{ provider = $provider; slots = $slots; running = @($running | ForEach-Object id); starting = @($starting | ForEach-Object id); queued = @($queued | ForEach-Object id) }
  }
}

function Get-CrewDashboardState([string]$JobId, [string]$UpdateId, $Overrides) {
  $now = [DateTimeOffset]::Now
  $cfg = Read-CrewConfig
  $script:CrewApplyEnabled = Test-CrewApplyEnabled $cfg
  $tick = [Environment]::TickCount64
  $refresh = Read-CrewUsageFile $script:UsageRefreshFile
  $usageRevision = "$($refresh.claude.at)/$($refresh.codex.at)"
  if (-not $script:DashboardCache -or $tick - $script:DashboardCache.tick -ge 10000) {
    $script:DashboardCache = @{ tick = $tick; models = Test-OllamaReady -Cfg $cfg -LoopbackOnly
      system = @(Read-CrewDashboardSample -Stream system -Lines 32 -Cutoff $now.AddMinutes(-30).ToUnixTimeMilliseconds() | ForEach-Object { ConvertTo-CrewComputer $_ })
      network = @(Read-CrewDashboardSample -Stream network -Lines 32 -Cutoff $now.AddHours(-1).ToUnixTimeMilliseconds()) }
  }
  $cache = $script:DashboardCache; $models = $cache.models
  if ($cache.usageRevision -ne $usageRevision) {
    $cache.claude = Get-ClaudeUsage; $cache.codex = Get-CodexUsage; $cache.usageRevision = $usageRevision
  }
  $mode = Get-CrewMode -Claude $cache.claude -Codex $cache.codex -Cfg $cfg
  $tiers = [ordered]@{ local = $cfg.tiers.local.model; 'local-plus' = $cfg.tiers.'local-plus'.model }
  $jobsAvailable = $false
  $records = @(Read-CrewJobs -Available ([ref]$jobsAvailable))
  $model = Get-CrewProjectModel $records $now -UpdateId $UpdateId -Overrides $Overrides
  $jobs = @(foreach ($record in $records) { if ($record.id) { ConvertTo-CrewDashboardJob -Record $record -ProjectId ($model.jobs[$record.id] ?? 'unassigned') -Now $now -IncludeGuard } })
  $computer = Read-CrewDashboardSample system 4 | Select-Object -Last 1 | ForEach-Object { ConvertTo-CrewComputer $_ }
  $typical = @{}
  foreach ($group in $jobs | Where-Object { $_.status -eq 'done' -and $_.tier -and $null -ne $_.durationSec } | Group-Object tier) {
    $typical[$group.Name] = Get-CrewQuantile @($group.Group.durationSec | ForEach-Object { $_ * 1000 }) 0.5
  }
  $state = [ordered]@{
    generated = $now.ToString('o')
    version = $cfg.version
    build = $script:DashboardBuild
    computer = $computer
    typicalMs = $typical
    limits = @{
      maxConcurrent = $cfg.maxConcurrent; maxLocalConcurrent = $cfg.maxLocalConcurrent; hardPerDay = $cfg.hardPerDay
      hardToday = @($jobs | Where-Object { $_.tier -eq 'hard' -and $_.status -notin 'refused', 'queued' -and $_.startTs -ge ([DateTimeOffset]$now.Date).ToUnixTimeMilliseconds() }).Count
      claudeSaverAt = $cfg.routing.claudeSaverAt; claudeCriticalAt = $cfg.routing.claudeCriticalAt; codexSaverAt = $cfg.routing.codexSaverAt; codexStopAt = $cfg.routing.codexStopAt
    }
    mode = $mode.mode
    modeReason = $mode.advice
    usage = @{
      claude = Get-CrewDashboardUsage -Usage $cache.claude -Pace $mode.claudePace -Attempt $refresh.claude
      codex = Get-CrewDashboardUsage -Usage $cache.codex -Pace $mode.codexPace -Attempt $refresh.codex
    }
    usageRefreshing = Test-CrewDashboardUsageRefreshing
    local = @{ up = ($null -ne $models); models = @($models | Where-Object { $_ -like 'crew-*' -or $_ -in $tiers.Values }); tiers = $tiers }
    dispatcher = @{
      running = Test-CrewDispatcherRunning -ReadOnly
      log = @(Get-Content -LiteralPath (Join-Path $script:CrewDir 'dispatcher.log') -Tail 8 -ErrorAction SilentlyContinue | ForEach-Object { Protect-CrewControlRoomText $_ })
    }
    heartbeat = Get-CrewDashboardHeartbeat
    handoffs = @(Get-ChildItem -LiteralPath (Join-Path $script:CrewDir 'handoffs') -Filter '*.md' -File -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -notlike '*.done.md' } | Sort-Object -Property Name | ForEach-Object {
        @{ name = $_.Name; lines = @(Get-Content -LiteralPath $_.FullName -TotalCount 3 -ErrorAction SilentlyContinue | ForEach-Object { Protect-CrewControlRoomText $_ }) }
      })
    jobs = @($jobs | Sort-Object -Property @{ Expression = { if ($_.status -in 'running', 'starting') { 0 } elseif ($_.status -eq 'queued') { 1 } else { 2 } } },
      @{ Expression = { if ($_.status -eq 'queued') { -($_.queuedTs ?? 0) } else { $_.endTs ?? $_.startTs ?? 0 } }; Descending = $true } -Stable | Select-Object -First 200)
  }
  Set-CrewDashboardPhase @($jobs | Where-Object { $_.status -in 'running', 'starting' })
  $state.crew = @(Get-CrewDashboardLane -Jobs $jobs -Typical $typical -Limits $state.limits -Mode $mode -NowTs $now.ToUnixTimeMilliseconds() -LocalUp $state.local.up)
  $samples = @{ computer = $computer; local = $state.local; models = $models; system = $cache.system; network = $cache.network; heartbeat = $state.heartbeat; telemetry = Test-CrewTelemetry $cfg }
  $observation = @{ active = @{}; available = @{} }
  if ($jobsAvailable) { $observation.available.jobs = $true }
  $state.alerts = @(Get-CrewAlert -Jobs $jobs -Projects $model.projects -Usage $state.usage -Mode $mode -Config $cfg -Samples $samples -Now $now -Dismissed $model.dismissed -Observation $observation)
  Clear-CrewAlertDismissal $model.dismissed $observation
  $script:DashboardAlertEvidence = $observation.active
  $state.projects = @(Get-CrewProjectSummary -Projects $model.projects -Jobs $jobs -Alerts $state.alerts -Now $now)
  foreach ($job in $jobs) {
    foreach ($field in 'encodingBroken', 'blockedSecrets', 'largeDeletes') { $job.PSObject.Properties.Remove($field) }
  }
  if ($JobId -cmatch '\A[0-9]{4}-[0-9]{6}-[0-9a-f]{4}\z') {
    $dir = Join-Path $script:RunsDir $JobId
    $record = $records | Where-Object { $_.id -ceq $JobId -and $_.dir -ceq $dir } | Select-Object -First 1
    if ($record) {
      $run = Get-Item -LiteralPath $dir -ErrorAction SilentlyContinue
      $root = Get-Item -LiteralPath $script:RunsDir -ErrorAction SilentlyContinue
      if ($run -and $root -and -not (($run.Attributes -bor $root.Attributes) -band [IO.FileAttributes]::ReparsePoint)) {
        $state.detail = @{
          id = $JobId
          job = $jobs | Where-Object id -CEQ $JobId | Select-Object -First 1
          brief = Read-CrewDashboardText -Path (Join-Path $dir 'brief.md')
          result = Read-CrewDashboardText -Path (Join-Path $dir 'result.md')
        }
      }
    }
  }
  return $state
}

function Test-CrewDashboardSince([string]$Since) {
  return ($Since -cmatch '\A([1-9][0-9]{0,3})([dh])\z' -and [int]$Matches[1] -le 2160 -and ($Matches[2] -eq 'h' -or [int]$Matches[1] -le 90))
}

function Read-CrewDashboardBody($Request) {
  $buffer = [byte[]]::new(16KB + 1); $length = 0
  while ($length -lt $buffer.Length) {
    $size = $Request.InputStream.Read($buffer, $length, $buffer.Length - $length)
    if (-not $size) { break }
    $length += $size
  }
  if ($length -gt 16KB) { throw [IO.InvalidDataException]::new() }
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($buffer, 0, $length)
  $value = ConvertFrom-Json -InputObject $text -AsHashtable -DateKind String -Depth 8 -NoEnumerate -ErrorAction Stop
  if ($value -isnot [Collections.IDictionary]) { throw [ArgumentException]::new() }
  return $value
}

if ($MyInvocation.InvocationName -ne '.') {
  if ($BindAddress -notin '127.0.0.1', '::1', 'localhost') {
    [Console]::Error.WriteLine('Control Room only allows loopback addresses: 127.0.0.1, ::1, or localhost.')
    exit 4
  }
  $ErrorActionPreference = 'Stop'
  $files = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $files['/'] = @{ name = 'index.html'; type = 'text/html; charset=utf-8' }
  foreach ($name in 'main.js', 'lib.js', 'charts.js', 'components.js', 'task-panel.js', 'view-home.js', 'view-tasks.js', 'view-alerts.js', 'view-insights.js', 'view-projects.js', 'view-system.js', 'view-events.js', 'view-running.js', 'running.js', 'telemetry.js') {
    $files["/app/$name"] = @{ name = $name; type = 'text/javascript; charset=utf-8' }
  }
  $files['/app/styles.css'] = @{ name = 'styles.css'; type = 'text/css; charset=utf-8' }
  $files['/app/icon.svg'] = @{ name = 'icon.svg'; type = 'image/svg+xml' }
  $files['/app/manifest.webmanifest'] = @{ name = 'manifest.webmanifest'; type = 'application/manifest+json' }
  $assetDir = Join-Path $PSScriptRoot 'app'
  $projectPattern = '[a-z0-9][a-z0-9-]{0,39}'; $jobPattern = $script:CrewReviewIdPattern
  $address = if ($BindAddress -eq '::1') { '[::1]' } else { '127.0.0.1' }
  $url = 'http://{0}:{1}/' -f $address, $Port
  $allowedHosts = @("127.0.0.1:$Port", "localhost:$Port", "[::1]:$Port")
  $listener = [Net.HttpListener]::new()
  try {
    $listener.Prefixes.Add($url)
    $listener.Start()
    $lastUsageCheck = 0; $usageInterval = 3
    Write-Output "Crew Control Room: $url (Ctrl+C to stop)"
    if ($Open) {
      if ($IsWindows) { Start-Process -FilePath $url }
      elseif ($IsMacOS) { & open $url }
      else { & xdg-open $url }
    }
    while ($listener.IsListening) {
      $pending = $listener.GetContextAsync()
      while (-not $pending.IsCompleted) {
        $tick = [Environment]::TickCount64
        if ($script:LastStatePoll -and $tick - $script:LastStatePoll -lt 30000 -and $tick - $lastUsageCheck -ge 1000) {
          $lastUsageCheck = $tick
          $null = Start-CrewDashboardUsageRefresh -Interval $usageInterval
        }
        Start-Sleep -Milliseconds 20
      }
      $context = $pending.GetAwaiter().GetResult()
      $request = $context.Request; $response = $context.Response
      $path = ($request.RawUrl -split '\?', 2)[0]; $hostHeader = $request.Headers['Host']
      $response.Headers['X-Content-Type-Options'] = 'nosniff'
      $response.Headers['Content-Security-Policy'] = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
      $response.Headers['Cache-Control'] = 'no-store'
      $response.ContentType = 'application/json; charset=utf-8'
      $body = $null; $bytes = $null
      try {
        try {
          if ($hostHeader -notin $allowedHosts -or -not [Net.IPAddress]::IsLoopback($request.RemoteEndPoint.Address) -or
              -not [Net.IPAddress]::IsLoopback($request.LocalEndPoint.Address)) {
            $response.StatusCode = 403; $body = @{ error = 'Forbidden' }
          } elseif ($request.HttpMethod -ceq 'POST' -and ($path -cin '/api/alerts/dismiss', '/api/usage/refresh' -or $path -cmatch "\A/api/projects/$projectPattern\z" -or $path -cmatch "\A/api/jobs/$jobPattern/(verdict|apply)\z")) {
            $project = if ($path -cmatch "\A/api/projects/($projectPattern)\z") { $Matches[1] }
            $jobRoute = if ($path -cmatch "\A/api/jobs/($jobPattern)/(verdict|apply)\z") { @{ id = $Matches[1]; action = $Matches[2] } }
            if ($request.Headers['X-Crew-App'] -cne '1' -or $request.Headers['Origin'] -cne "http://$hostHeader") {
              $response.StatusCode = 403; $body = @{ error = 'Forbidden' }
            } elseif ($request.ContentType -notmatch '^application/json(?:\s*;.*)?$') {
              $response.StatusCode = 415; $body = @{ error = 'Expected application/json' }
            } elseif ($request.ContentLength64 -gt 16KB) {
              $response.StatusCode = 413; $body = @{ error = 'Body exceeds 16 KiB' }
            } else {
              try { $inputObject = Read-CrewDashboardBody $request }
              catch [IO.InvalidDataException] { $response.StatusCode = 413; $body = @{ error = 'Body exceeds 16 KiB' } }
              catch { $response.StatusCode = 400; $body = @{ error = 'Invalid JSON body' } }
              if (-not $body) {
                if ($path -ceq '/api/usage/refresh') {
                  if ($inputObject.Count) { throw [ArgumentException]::new() }
                  $body = @{ started = Start-CrewDashboardUsageRefresh -Interval 0 }
                } elseif ($jobRoute.action -ceq 'verdict') {
                  if ($inputObject.result -isnot [string] -or ($null -ne $inputObject.reason -and $inputObject.reason -isnot [string]) -or
                      ($inputObject.Contains('testsPassed') -and $inputObject.testsPassed -isnot [bool]) -or
                      ($inputObject.Keys | Where-Object { $_ -cnotin 'result', 'reason', 'testsPassed' })) { throw [ArgumentException]::new() }
                  $saved = Set-CrewVerdict $jobRoute.id $inputObject.result -Reason $inputObject.reason -TestsPassed ([bool]$inputObject.testsPassed)
                  if ($saved.error) { $response.StatusCode = $saved.status; $body = @{ error = $saved.error } }
                  else {
                    $record = [pscustomobject]$saved.job; $record | Add-Member -NotePropertyName dir -NotePropertyValue (Join-Path $script:RunsDir $record.id) -Force
                    $model = Get-CrewProjectModel @(Read-CrewJobs)
                    $body = @{ job = ConvertTo-CrewDashboardJob -Record $record -ProjectId ($model.jobs[$record.id] ?? 'unassigned') -Now ([DateTimeOffset]::Now) }
                  }
                } elseif ($jobRoute.action -ceq 'apply' -and -not (Test-CrewApplyEnabled (Read-CrewConfig))) {
                  $response.StatusCode = 403; $body = @{ error = 'Creating branches from the app is turned off.' }
                } elseif ($jobRoute.action -ceq 'apply') {
                  if ($inputObject.Count -ne 2 -or $inputObject.patchHash -isnot [string] -or $inputObject.patchHash -cnotmatch '\A[0-9a-f]{64}\z' -or
                      $inputObject.action -isnot [string] -or $inputObject.action -cnotin 'branch', 'delete-branch') { throw [ArgumentException]::new() }
                  $confirmation = $request.Headers['X-Crew-Review']
                  $result = Invoke-CrewReviewAction $jobRoute.id $inputObject.action -Hash $inputObject.patchHash -Confirmation $confirmation
                  $response.StatusCode = $result.status; $body = $result.view
                } elseif ($project) {
                  $body = (Get-CrewDashboardState -UpdateId $project -Overrides $inputObject).projects | Where-Object id -ceq $project
                } elseif ($inputObject.Count -eq 2 -and $inputObject.id -is [string] -and $inputObject.id -cmatch "\A[a-z-]+:$($projectPattern):[0-9a-f]{12}\z" -and $inputObject.dismissed -is [bool]) {
                  $evidence = if ($script:DashboardAlertEvidence) { $script:DashboardAlertEvidence[$inputObject.id] }
                  $null = Get-CrewProjectModel @(Read-CrewJobs) -AlertId $inputObject.id -Dismissed $inputObject.dismissed -Evidence $evidence
                  $body = @{ ok = $true }
                } else { throw [ArgumentException]::new() }
              }
            }
          } elseif ($request.HttpMethod -cne 'GET') {
            $response.StatusCode = 405; $response.Headers['Allow'] = 'GET'; $body = @{ error = 'Method not allowed' }
          } elseif ($files.ContainsKey($path)) {
            $asset = $files[$path]; $file = Join-Path $assetDir $asset.name
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw [Collections.Generic.KeyNotFoundException]::new() }
            $bytes = [IO.File]::ReadAllBytes($file)
            $response.ContentType = $asset.type; $response.Headers['Cache-Control'] = 'no-cache'
          } elseif ($path -ceq '/api/analytics' -or $path -ceq '/api/events') {
            $since = $request.QueryString['since']; $project = $request.QueryString['project']
            $jobId = $request.QueryString['job']; $limit = $request.QueryString['limit']
            if ($path -ceq '/api/events' -and $null -eq $since) { $since = '7d' }
            if (-not (Test-CrewDashboardSince $since)) {
              $response.StatusCode = 400
              if ($path -ceq '/api/analytics') { $response.ContentType = 'text/plain; charset=utf-8'; $bytes = [Text.Encoding]::UTF8.GetBytes('Bad since') }
              else { $body = @{ error = 'Bad since' } }
            } elseif (($null -ne $project -and $project -cnotmatch "\A$projectPattern\z") -or
                ($path -ceq '/api/events' -and (($null -ne $jobId -and $jobId -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}\z') -or
                  ($null -ne $limit -and ($limit -notmatch '^[1-9][0-9]{0,3}$' -or [int]$limit -gt 1000))))) {
              throw [ArgumentException]::new()
            } elseif ($path -ceq '/api/events') { $body = Get-CrewEventView $since $project $jobId ($limit ?? 300) }
            else { $body = Get-CrewDashboardAnalytics $since $project }
          } elseif ($path -ceq '/api/state') {
            $script:LastStatePoll = [Environment]::TickCount64
            $body = Get-CrewDashboardState -JobId $request.QueryString['job']
            $usageInterval = if ($body.jobs | Where-Object status -eq 'running' | Select-Object -First 1) { 1 } else { 3 }
          } elseif ($path -cmatch "\A/api/jobs/($jobPattern)/apply\z") {
            if (-not (Test-CrewApplyEnabled (Read-CrewConfig))) { throw [UnauthorizedAccessException]::new() }
            $record = Get-CrewReviewRecord $Matches[1]
            if (-not $record) { throw [Collections.Generic.KeyNotFoundException]::new() }
            $body = (Get-CrewReviewCheck $record -PreviewHash $request.QueryString['patchHash']).view
          } elseif ($path -ceq '/api/job') {
            $jobId = $request.QueryString['id']
            if ($jobId -cnotmatch "\A$jobPattern\z") { throw [ArgumentException]::new() }
            $body = Get-CrewDashboardJob $jobId
          } else { throw [Collections.Generic.KeyNotFoundException]::new() }
        } catch [UnauthorizedAccessException] { $response.StatusCode = 403; $body = @{ error = 'Creating branches from the app is turned off.' } }
        catch [Collections.Generic.KeyNotFoundException] { $response.StatusCode = 404; $body = @{ error = 'Not found' } }
        catch [ArgumentException] { $response.StatusCode = 400; $body = @{ error = 'Invalid request' } }
        catch { $response.StatusCode = 500; $body = @{ error = 'Control Room data unavailable' } }
        if ($null -eq $bytes) { $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 20 -Compress)) }
        $response.ContentLength64 = $bytes.Length
        $response.OutputStream.Write($bytes, 0, $bytes.Length)
      } catch [Net.HttpListenerException], [IO.IOException] { }
      finally { $response.Close() }
    }
  } finally { $listener.Close() }
}
