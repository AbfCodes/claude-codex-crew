if (-not (Get-Command Read-CrewConfig -CommandType Function -ErrorAction SilentlyContinue)) {
  . (Join-Path $PSScriptRoot 'crew-lib.ps1')
}

$script:CrewTierRanks = @{ local = 1; 'local-plus' = 2; bulk = 3; standard = 4; review = 5; hard = 6 }
$script:CrewDashboardAnalyticsCache = @{}
. (Join-Path $PSScriptRoot 'crew-projects-lib.ps1')

function ConvertTo-CrewAnalyticsTimestamp($Value) {
  if ($Value -is [ValueType] -and $Value -isnot [datetime] -and $Value -isnot [DateTimeOffset]) { return [long]$Value }
  $date = [DateTimeOffset]::MinValue
  if ([DateTimeOffset]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, 'AssumeLocal', [ref]$date)) {
    return $date.ToUnixTimeMilliseconds()
  }
}

function Get-CrewAnalyticsCutoff([string]$Since, [DateTimeOffset]$Now) {
  if ($Since -notmatch '^([1-9][0-9]*)([dh])$') { throw 'Since must be a positive number of days or hours (for example, 7d or 12h).' }
  $hours = [double]$Matches[1] * $(if ($Matches[2] -eq 'd') { 24 } else { 1 })
  return $Now.AddHours(-$hours).ToUnixTimeMilliseconds()
}

function Read-CrewAnalyticsStream([string]$Stream, [long]$Cutoff = 0) {
  $firstDay = [DateTimeOffset]::FromUnixTimeMilliseconds($Cutoff).ToString('yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
  $dir = Join-Path $script:CrewDir 'telemetry'
  foreach ($file in Get-ChildItem -LiteralPath $dir -File -Filter "$Stream-*.jsonl" -ErrorAction SilentlyContinue) {
    if ($file.BaseName -notmatch "^$Stream-([0-9]{8})$" -or $Matches[1] -lt $firstDay) { continue }
    foreach ($line in Get-Content -LiteralPath $file.FullName -ErrorAction SilentlyContinue) {
      try {
        $entry = ConvertFrom-Json -InputObject $line -AsHashtable -DateKind String -ErrorAction Stop
        if ($entry -is [System.Collections.IDictionary] -and $null -ne $entry.ts -and $entry.ts -ge $Cutoff) { $entry }
      } catch { }
    }
  }
}

function Get-CrewGuardCount($Value) {
  if ($null -eq $Value) { return 0 }
  if ($Value -is [ValueType]) { return [int]$Value }
  return @($Value).Count
}

function ConvertTo-CrewAnalyticsJob($Record, $Events) {
  $ended = $Events | Where-Object type -in 'job.ended', 'job.cancelled' | Select-Object -Last 1
  $started = $Events | Where-Object type -eq 'job.started' | Select-Object -Last 1
  $requested = $Events | Where-Object type -eq 'job.requested' | Select-Object -First 1
  $reviewed = $Events | Where-Object type -eq 'job.reviewed' | Select-Object -Last 1
  $lastState = $Events | Where-Object { $_.type -in 'job.queued', 'job.started', 'job.ended', 'job.cancelled' } | Select-Object -Last 1
  $hasStarted = $false; $requeued = $false
  foreach ($telemetryEvent in $Events) {
    if ($telemetryEvent.type -eq 'job.started') { $hasStarted = $true }
    if ($telemetryEvent.type -eq 'job.queued' -and $hasStarted) { $requeued = $true; break }
  }
  $phases = [ordered]@{}
  foreach ($telemetryEvent in $Events | Where-Object type -eq 'phase.end') { $phases[$telemetryEvent.name] = $telemetryEvent.durationMs }
  foreach ($property in $Record.telemetry.phases.PSObject.Properties) { $phases[$property.Name] = $property.Value }
  $tokens = $Record.tokens ?? $ended.tokens
  $rate = $ended.tokensPerSec
  if ($null -eq $rate -and $null -ne $tokens -and $phases.worker_run -gt 0) { $rate = $tokens * 1000 / $phases.worker_run }
  $startTs = $started.ts ?? (ConvertTo-CrewAnalyticsTimestamp $Record.started)
  $endTs = $ended.ts ?? (ConvertTo-CrewAnalyticsTimestamp $Record.ended)
  $totalMs = $Record.telemetry.totalMs ?? $ended.totalMs
  if ($null -eq $totalMs -and $null -ne $Record.durationSec) { $totalMs = $Record.durationSec * 1000 }
  $queueWaitMs = $Record.telemetry.queueWaitMs ?? $ended.queueWaitMs
  $tier = $Record.tier ?? $ended.tier ?? $started.tier ?? $requested.tier
  $provider = $Record.provider ?? $ended.provider ?? $started.provider
  $fallbackFrom = $Record.fallbackFrom ?? $ended.fallbackFrom
  $status = $Record.status ?? $(switch ($lastState.type) { 'job.queued' { 'queued' }; 'job.started' { 'running' }; default { $ended.status } })
  if ($status -eq 'canceled') { $status = 'cancelled' }
  return [pscustomobject]@{
    id = $Record.id ?? ($Events | Select-Object -First 1).jobId; name = $Record.name
    provider = $provider ?? $requested.provider; actualProvider = $provider
    requestedProvider = $requested.provider; model = $Record.model ?? $ended.model ?? $started.model; tier = $tier
    category = $Record.category ?? $ended.category ?? $requested.category; mode = $Record.mode ?? $ended.mode ?? $requested.mode
    status = $status; fallbackFrom = $fallbackFrom
    routingReason = $Record.routingReason ?? $ended.routingReason
    result = $Record.verdict.result ?? $reviewed.result; testsPassed = $Record.verdict.testsPassed ?? $reviewed.testsPassed
    verdictTs = $Record.verdict.ts ?? $reviewed.ts
    totalMs = $totalMs; queueWaitMs = $queueWaitMs; phases = $phases
    elapsedMs = if ($null -ne $totalMs) { $totalMs + $queueWaitMs }
    tokens = $tokens; tokensPerSec = $rate; startTs = $startTs; endTs = $endTs
    queuedTs = $Record.telemetry.queuedTs ?? (ConvertTo-CrewAnalyticsTimestamp $Record.queuedAt) ?? ($Events | Where-Object type -eq 'job.queued' | Select-Object -Last 1).ts ?? $requested.ts
    filesChanged = Get-CrewGuardCount ($Record.filesChanged ?? $ended.filesChanged)
    ts = $endTs ?? $startTs ?? $requested.ts ?? (ConvertTo-CrewAnalyticsTimestamp $Record.queuedAt) ?? ($Events | Where-Object type -ne 'job.reviewed' | Select-Object -First 1).ts
    requestedTs = $requested.ts ?? (ConvertTo-CrewAnalyticsTimestamp $Record.queuedAt) ?? $startTs
    requeued = $requeued
    outOfScope = Get-CrewGuardCount ($ended.outOfScope ?? $Record.outOfScope)
    bomStripped = Get-CrewGuardCount ($ended.bomStripped ?? $Record.bomStripped)
    ollamaPs = @($ended.ollamaPsBefore; $ended.ollamaPsAfter)
    escalated = [bool]($fallbackFrom -and $tier -and $script:CrewTierRanks.ContainsKey($fallbackFrom) -and
      $script:CrewTierRanks[$tier] -gt $script:CrewTierRanks[$fallbackFrom])
  }
}

function Get-CrewAnalyticsJob($Events, $Records = @(Read-CrewJobs)) {
  $byId = @{}
  foreach ($group in $Events | Where-Object jobId | Group-Object -Property jobId) { $byId[$group.Name] = @($group.Group | Sort-Object -Property ts -Stable) }
  foreach ($record in $Records) {
    if (-not $record.id) { continue }
    ConvertTo-CrewAnalyticsJob $record $byId[$record.id]
    $byId.Remove($record.id)
  }
  foreach ($jobEvents in $byId.Values) { ConvertTo-CrewAnalyticsJob $null $jobEvents }
}

function Get-CrewQuantile($Values, [double]$Fraction) {
  $sorted = @($Values | Where-Object { $null -ne $_ } | Sort-Object)
  if (-not $sorted.Count) { return }
  $index = ($sorted.Count - 1) * $Fraction
  $lower = [int][math]::Floor($index)
  $upper = [int][math]::Ceiling($index)
  return [math]::Round($sorted[$lower] + ($index - $lower) * ($sorted[$upper] - $sorted[$lower]), 2)
}

function Get-CrewTiming($Values) {
  return @{ median = Get-CrewQuantile $Values 0.5; p90 = Get-CrewQuantile $Values 0.9 }
}

function Get-CrewAcceptance($Jobs) {
  $verdicted = @($Jobs | Where-Object { $_.result -in 'accepted', 'accepted-with-fixes', 'rejected' }).Count
  $clean = @($Jobs | Where-Object result -eq 'accepted').Count
  $accepted = $clean + @($Jobs | Where-Object result -eq 'accepted-with-fixes').Count
  return @{
    verdicted = $verdicted; clean = $clean; accepted = $accepted
    cleanRate = if ($verdicted) { $clean / $verdicted }
    acceptanceRate = if ($verdicted) { $accepted / $verdicted }
  }
}

function Get-CrewMemberFigure($Jobs, $Records, [long]$Cutoff, [long]$Now) {
  $active = @{}
  foreach ($record in $Records) {
    if ($record.id -and $record.status -in 'starting', 'running') { $active[$record.id] = Test-JobAlive -Job $record }
  }
  $included = foreach ($job in $Jobs) {
    $stamp = switch ($job.status) {
      'queued' { $job.queuedTs }
      { $_ -in 'running', 'starting' } { $job.startTs ?? $job.queuedTs }
      default { $job.ts }
    }
    $status = $job.status
    if ($status -in 'starting', 'running' -and -not $active[$job.id]) { $status = 'lost' }
    if ($status -notin 'queued', 'starting', 'running' -and ($null -eq $stamp -or $stamp -lt $Cutoff -or $stamp -gt $Now)) { continue }
    $workMs = if ($status -notin 'queued', 'refused') {
      if ($null -ne $job.totalMs) { $job.totalMs }
      elseif ($job.startTs -and $job.endTs) { [math]::Max(0, $job.endTs - $job.startTs) }
      elseif ($job.startTs -and $status -in 'starting', 'running') { [math]::Max(0, $Now - $job.startTs) }
    }
    [pscustomobject]@{
      provider = $job.provider ?? 'codex'; model = $job.model; tier = $job.tier; status = $status
      tokens = $job.tokens; workMs = $workMs; filesChanged = $job.filesChanged; result = $job.result
    }
  }
  foreach ($group in $included | Group-Object -Property provider, model, tier) {
    $rows = $group.Group
    $counts = @{}
    foreach ($row in $rows) { if ($row.status) { $counts[$row.status]++ } }
    $first = $rows[0]
    @{
      provider = $first.provider; model = $first.model; tier = $first.tier; tasks = $group.Count
      running = 0 + $counts.running; starting = 0 + $counts.starting; queued = 0 + $counts.queued; done = 0 + $counts.done; refused = 0 + $counts.refused
      failed = 0 + $counts.failed + $counts.timeout + $counts.lost; cancelled = 0 + $counts.cancelled
      tokens = 0 + ($rows | Measure-Object -Property tokens -Sum).Sum
      workMs = 0 + ($rows | Measure-Object -Property workMs -Sum).Sum
      medianMs = Get-CrewQuantile $rows.workMs 0.5
      filesChanged = 0 + ($rows | Measure-Object -Property filesChanged -Sum).Sum
      accepted = @($rows | Where-Object result -eq 'accepted').Count
      acceptedWithFixes = @($rows | Where-Object result -eq 'accepted-with-fixes').Count
      rejected = @($rows | Where-Object result -eq 'rejected').Count
    }
  }
}

function Get-CrewReviewFigure($Jobs, $Events, [long]$Cutoff, [long]$Now) {
  $counts = @{ accepted = 0; 'accepted-with-fixes' = 0; rejected = 0 }
  $last = @{}
  foreach ($eventRow in $Events) {
    if ($eventRow.type -ne 'job.reviewed' -or -not $eventRow.jobId -or $eventRow.ts -lt $Cutoff -or $eventRow.ts -gt $Now -or
      -not $eventRow.result -or -not $counts.ContainsKey($eventRow.result)) { continue }
    $counts[$eventRow.result]++
    if ($eventRow.ts -ge $last[$eventRow.jobId].ts) { $last[$eventRow.jobId] = $eventRow }
  }
  foreach ($job in $Jobs) {
    $stamp = ConvertTo-CrewAnalyticsTimestamp $job.verdictTs
    if ($null -ne $stamp -and $stamp -ge $Cutoff -and $stamp -le $Now -and $job.result -and $counts.ContainsKey($job.result) -and
      ($last[$job.id].result -ne $job.result -or $last[$job.id].ts -lt $stamp)) { $counts[$job.result]++ }
  }
  return @{ total = $counts.accepted + $counts.'accepted-with-fixes' + $counts.rejected
    accepted = $counts.accepted; acceptedWithFixes = $counts.'accepted-with-fixes'; rejected = $counts.rejected }
}

function Get-CrewScorecardVerdict($Acceptance, [int]$Violations, $Cfg) {
  if ($Acceptance.verdicted -lt ($Cfg.scorecard.minJobs ?? 5) -or -not $Acceptance.verdicted) { return 'not-enough-data' }
  $clean = [long]$Acceptance.clean * 100
  if ($clean -ge [long]($Cfg.scorecard.reliableCleanPct ?? 80) * $Acceptance.verdicted -and $Violations -eq 0) { return 'reliable' }
  if ($clean -ge [long]($Cfg.scorecard.reviewPct ?? 50) * $Acceptance.verdicted) { return 'use-with-review' }
  return 'avoid'
}

function Get-CrewRoutingScorecardVerdict($Records, [string]$Model, [string]$Category, $Cfg) {
  $now = [DateTimeOffset]::UtcNow
  $path = Join-Path $script:CrewDir 'telemetry/state-scorecard.json'
  $cache = $null
  try { $cache = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { }
  if (-not $cache -or $cache.ts -le $now.AddMinutes(-10).ToUnixTimeMilliseconds()) {
    $events = @(Read-CrewAnalyticsStream 'events' ($now.AddDays(-30).ToUnixTimeMilliseconds()))
    $cutoff = Get-CrewAnalyticsCutoff '7d' $now
    $jobs = @(Get-CrewAnalyticsJob $events $Records | Where-Object ts -ge $cutoff)
    $cache = @{ ts = $now.ToUnixTimeMilliseconds(); entries = (Get-CrewScorecard -Jobs $jobs -History @() -Cfg $Cfg).entries }
    try {
      $null = [IO.Directory]::CreateDirectory((Split-Path $path))
      Write-CrewFileAtomic -Path $path -Text ($cache | ConvertTo-Json -Depth 5 -Compress)
    } catch { }
  }
  $entry = $cache.entries | Where-Object { $_.model -eq $Model -and $_.category -eq $Category } | Select-Object -First 1
  return Get-CrewScorecardVerdict -Acceptance $entry -Violations ([int]($entry.guardViolationsPerJob -gt 0)) -Cfg $Cfg
}

function Get-CrewScorecard($Jobs, $History, $Cfg) {
  $entries = @(foreach ($group in $Jobs | Where-Object { $_.model -and $_.category } | Group-Object -Property model, category) {
    $rows = $group.Group
    $acceptance = Get-CrewAcceptance $rows
    $violations = ($rows | Measure-Object -Property outOfScope -Sum).Sum + ($rows | Measure-Object -Property bomStripped -Sum).Sum
    $acceptance + @{
      model = $rows[0].model; category = $rows[0].category; jobs = $rows.Count
      guardViolationsPerJob = $violations / $rows.Count
      escalationRate = @($rows | Where-Object escalated).Count / $rows.Count
      medianTotalMs = Get-CrewQuantile $rows.totalMs 0.5
      medianTokensPerSec = Get-CrewQuantile $rows.tokensPerSec 0.5
      verdict = Get-CrewScorecardVerdict -Acceptance $acceptance -Violations $violations -Cfg $Cfg
    }
  })
  $trend = @(foreach ($group in $History | Where-Object model | Group-Object -Property model, {
    $day = [DateTimeOffset]::FromUnixTimeMilliseconds($_.ts).UtcDateTime.Date
    $day.AddDays(-(([int]$day.DayOfWeek + 6) % 7)).ToString('yyyy-MM-dd')
  }) {
    $stats = Get-CrewAcceptance $group.Group
    @{ model = $group.Group[0].model; week = $group.Values[1]; jobs = $group.Count; cleanRate = $stats.cleanRate; verdicted = $stats.verdicted }
  })
  return @{ entries = $entries; trend = $trend }
}

function Get-CrewProviderHost([string]$Provider, $Cfg) {
  switch ($Provider) {
    'codex' { 'api.openai.com'; 'chatgpt.com' }
    'claude' { 'api.anthropic.com' }
    'ollama' { $uri = $null; if ([uri]::TryCreate((Get-CrewOllamaUrl $Cfg), 'Absolute', [ref]$uri)) { $uri.IdnHost } }
  }
}

<# Slow means elapsed time > tier p90 or > 2x tier median. Collect every matching cause:
   queue: >50% waiting for limits or slots; gpu-spill: sizeMB > vramMB or model_ensure >30s.
   slow-model: >60% in worker_run and <50% of model median tokens/sec. For that rule only,
   add throttling for GPU >=83C or powerLimited, and battery for onAC=false during the job.
   network: provider endpoint failed or TTFB >1500ms within 10 minutes of the job window.
   contention: lock_wait >20% of total or >30s. #>
function Get-CrewSlowCause($Job, $ModelMedian, $System, $Network, $Cfg) {
  if ($Job.queueWaitMs -gt 0.5 * $Job.elapsedMs) { @{ rule = 'queue'; detail = "Waited $($Job.queueWaitMs) ms for limits or slots." } }
  $spill = $Job.ollamaPs | Where-Object { $Job.model -and $_.name -ceq $Job.model -and $null -ne $_.vramMB -and $_.sizeMB -gt $_.vramMB } | Select-Object -First 1
  if ($spill -or $Job.phases.model_ensure -gt 30000) {
    $detail = if ($spill) { "Model uses $($spill.sizeMB) MB with $($spill.vramMB) MB in VRAM." } else { "Model setup took $($Job.phases.model_ensure) ms." }
    @{ rule = 'gpu-spill'; detail = $detail }
  }
  $start = $Job.startTs ?? $Job.requestedTs ?? $Job.ts
  $end = $Job.endTs ?? $Job.ts
  if ($Job.phases.worker_run -gt 0.6 * $Job.totalMs -and $null -ne $Job.tokensPerSec -and $Job.tokensPerSec -lt 0.5 * $ModelMedian) {
    @{ rule = 'slow-model'; detail = "Throughput was $($Job.tokensPerSec) tokens/s vs model median $ModelMedian." }
    $during = @($System | Where-Object { $_.ts -ge $start -and $_.ts -le $end })
    if ($during | Where-Object { $_.gpu.tempC -ge 83 -or $_.gpu.powerLimited -eq $true } | Select-Object -First 1) {
      @{ rule = 'throttling'; detail = 'GPU temperature reached 83 C or the GPU reported power limiting.' }
    }
    if ($during | Where-Object { $false -eq $_.power.onAC } | Select-Object -First 1) {
      @{ rule = 'battery'; detail = 'System was running on battery during the job.' }
    }
  }
  $hosts = @(Get-CrewProviderHost $Job.provider $Cfg)
  $near = $Network | Where-Object { $_.ts -ge ($start - 600000) -and $_.ts -le ($end + 600000) }
  $endpoint = $near.endpoints | Where-Object { $_.host -in $hosts -and (
    $_.error -in 'dns', 'tcp', 'http', 'dns_timeout', 'tcp_timeout', 'http_timeout' -or
    ($_.error -eq 'http_status' -and $_.status -ge 500 -and $_.status -lt 600) -or $_.ttfbMs -gt 1500)
  } | Select-Object -First 1
  if ($endpoint) { @{ rule = 'network'; detail = "Provider endpoint $($endpoint.host) was slow or failed." } }
  if ($Job.phases.lock_wait -gt 0.2 * $Job.totalMs -or $Job.phases.lock_wait -gt 30000) {
    @{ rule = 'contention'; detail = "Lock wait took $($Job.phases.lock_wait) ms." }
  }
}

# Dashboard JSON (timestamps in Unix ms): since, generatedTs,
# durations[{tier, provider, values:[ms]}], phases[{jobId, tier, model, startTs, phases:{name:ms}}] (last 30),
# queueWait[{ts, ms}], tokensPerSec[{model, median, samples}],
# system[{ts, cpuPct, ramUsedMB, ramTotalMB, gpuUtilPct, vramUsedMB, vramTotalMB}],
# jobMarkers[{jobId, startTs, endTs, provider}], network[{host, samples:[{ts, ttfbMs, ok}]}],
# bandwidth[{ts, mbps}], slowJobs[{jobId, tier, model, totalMs, causes:[{rule, detail}]}],
# scorecard[{model, category, jobs, acceptanceRate, cleanRate, guardViolationsPerJob,
#            escalationRate, medianMs, medianTokensPerSec, verdict}].
function Get-CrewDashboardAnalytics {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Preserves the function name used by crew-dashboard.ps1.')]
  param([string]$Since, [string]$ProjectId)
  $now = [DateTimeOffset]::UtcNow
  $cutoff = Get-CrewAnalyticsCutoff $Since $now
  $cacheCutoff = $now.AddSeconds(-60).ToUnixTimeMilliseconds()
  $cacheKey = "$Since/$ProjectId"
  $records = @(Read-CrewJobs)
  $projectModel = Get-CrewProjectModel $records
  $cached = $script:CrewDashboardAnalyticsCache[$cacheKey]
  if ($cached.generatedTs -gt $cacheCutoff) { return $cached }
  foreach ($key in @($script:CrewDashboardAnalyticsCache.Keys)) {
    if ($script:CrewDashboardAnalyticsCache[$key].generatedTs -le $cacheCutoff) { $script:CrewDashboardAnalyticsCache.Remove($key) }
  }
  $historyCutoff = [math]::Min($cutoff, $now.AddDays(-30).ToUnixTimeMilliseconds())
  $events = @(Read-CrewAnalyticsStream 'events' $historyCutoff)
  $scopedJobs = @(Get-CrewAnalyticsJob $events $records | Where-Object {
    -not $ProjectId -or ($projectModel.jobs[$_.id] ?? 'unassigned') -ceq $ProjectId
  })
  $history = @($scopedJobs | Where-Object ts -ge $historyCutoff)
  $reviewEvents = if ($ProjectId) { $events | Where-Object { $_.jobId -and ($projectModel.jobs[$_.jobId] ?? 'unassigned') -ceq $ProjectId } } else { $events }
  $members = @(Get-CrewMemberFigure -Jobs $scopedJobs -Records $records -Cutoff $cutoff -Now $now.ToUnixTimeMilliseconds())
  $reviews = Get-CrewReviewFigure -Jobs $scopedJobs -Events $reviewEvents -Cutoff $cutoff -Now $now.ToUnixTimeMilliseconds()
  $jobs = @($history | Where-Object ts -ge $cutoff | Sort-Object -Property ts)
  $cfg = Read-CrewConfig
  $scorecard = Get-CrewScorecard -Jobs $jobs -History $history -Cfg $cfg
  $timed = @($jobs | Where-Object { $_.tier -and $null -ne $_.totalMs })
  $tierTiming = @{}
  foreach ($group in $timed | Group-Object -Property tier) { $tierTiming[$group.Name] = Get-CrewTiming $group.Group.elapsedMs }
  $rates = @{}
  $throughput = @(foreach ($group in $jobs | Where-Object { $_.model -and $null -ne $_.tokensPerSec } | Group-Object -Property model) {
    $median = Get-CrewQuantile $group.Group.tokensPerSec 0.5
    $rates[$group.Name] = $median
    @{ model = $group.Name; median = $median; samples = $group.Count }
  })
  $slow = @($timed | Where-Object {
    $timing = $tierTiming[$_.tier]
    $_.elapsedMs -gt $timing.p90 -or $_.elapsedMs -gt 2 * $timing.median
  } | Sort-Object -Property elapsedMs -Descending | Select-Object -First 10)
  $sampleCutoff = $cutoff
  foreach ($job in $slow) { $sampleCutoff = [math]::Min($sampleCutoff, ($job.startTs ?? $job.requestedTs ?? $job.ts) - 600000) }
  $system = @(Read-CrewAnalyticsStream 'system' $sampleCutoff | Sort-Object -Property ts)
  $network = @(Read-CrewAnalyticsStream 'network' $sampleCutoff | Sort-Object -Property ts)
  $sampleSeries = {
    param($Rows, [switch]$PreferFailures)
    if ($Rows.Count -le 300) { $Rows; return }
    for ($sample = 0; $sample -lt 300; $sample++) {
      $first = [int][math]::Floor($sample * $Rows.Count / 300)
      $end = [int][math]::Floor(($sample + 1) * $Rows.Count / 300)
      $index = if ($sample -eq 299) { $end - 1 } else { $first }
      if ($PreferFailures) {
        for ($candidate = $first; $candidate -lt $end; $candidate++) {
          if (-not $Rows[$candidate].reachable) { $index = $candidate; break }
        }
      }
      $Rows[$index]
    }
  }
  $sampleWindow = {
    param($Rows, [long]$From, [long]$To)
    $first = 0; $end = $Rows.Count
    while ($first -lt $end) {
      $middle = [int][math]::Floor(($first + $end) / 2)
      if ($Rows[$middle].ts -lt $From) { $first = $middle + 1 } else { $end = $middle }
    }
    for ($index = $first; $index -lt $Rows.Count -and $Rows[$index].ts -le $To; $index++) { $Rows[$index] }
  }
  $endpoints = @{}
  $bandwidth = @(foreach ($snapshot in $network) {
    if ($snapshot.ts -lt $cutoff) { continue }
    foreach ($endpoint in $snapshot.endpoints) {
      if (-not $endpoint.host) { continue }
      if (-not $endpoints.ContainsKey($endpoint.host)) { $endpoints[$endpoint.host] = [Collections.Generic.List[object]]::new() }
      $endpoints[$endpoint.host].Add(@{ ts = $snapshot.ts; ttfbMs = $endpoint.ttfbMs; ok = $endpoint.ok; reachable = Test-CrewEndpointReachable $endpoint })
    }
    if ($null -ne $snapshot.bandwidth.mbps) { @{ ts = $snapshot.ts; mbps = $snapshot.bandwidth.mbps } }
  })
  $phaseNames = 'lock_wait', 'routing', 'model_ensure', 'prompt_build', 'worktree_create', 'worker_run', 'collect', 'guard_check', 'patch_write'
  $days = @{}
  foreach ($job in $jobs) {
    $day = [DateTimeOffset]::FromUnixTimeMilliseconds($job.ts).ToLocalTime().ToString('yyyy-MM-dd')
    $id = $projectModel.jobs[$job.id] ?? 'unassigned'; $key = "$day/$id"
    if (-not $days.ContainsKey($key)) { $days[$key] = @{ day = $day; projectId = $id; done = 0; failed = 0; refused = 0; cancelled = 0; other = 0; tokens = 0 } }
    $bucket = if ($job.status -in 'failed', 'timeout', 'lost') { 'failed' } elseif ($job.status -in 'done', 'refused', 'cancelled') { $job.status } else { 'other' }
    $days[$key][$bucket]++; $days[$key].tokens += $job.tokens
  }
  $analytics = [ordered]@{
    since = $Since; generatedTs = $now.ToUnixTimeMilliseconds(); project = $(if ($ProjectId) { $ProjectId })
    daily = @(foreach ($key in $days.Keys | Sort-Object) { $days[$key] })
    durations = @(foreach ($group in $timed | Group-Object -Property tier, { $_.provider ?? 'codex' }) {
      @{ tier = $group.Values[0]; provider = $group.Values[1]; values = @($group.Group.totalMs) }
    })
    phases = @(foreach ($job in $jobs | Where-Object startTs | Sort-Object -Property startTs -Descending | Select-Object -First 30) {
      $phases = [ordered]@{}
      foreach ($phase in $phaseNames) { if ($null -ne $job.phases[$phase]) { $phases[$phase] = $job.phases[$phase] } }
      @{ jobId = $job.id; tier = $job.tier; model = $job.model; startTs = $job.startTs; phases = $phases }
    })
    queueWait = @(foreach ($job in $jobs) { if ($null -ne $job.queueWaitMs) { @{ ts = $job.ts; ms = $job.queueWaitMs } } })
    tokensPerSec = $throughput
    members = $members; reviews = $reviews
    system = @(foreach ($row in (& $sampleSeries @($system | Where-Object ts -ge $cutoff))) {
      @{
        ts = $row.ts; cpuPct = $row.cpuPct; ramUsedMB = $row.ramUsedMB; ramTotalMB = $row.ramTotalMB
        gpuUtilPct = $row.gpu.utilPct; vramUsedMB = $row.gpu.vramUsedMB; vramTotalMB = $row.gpu.vramTotalMB
      }
    })
    jobMarkers = @(foreach ($job in $jobs) {
      if ($job.startTs -and $job.endTs) { @{ jobId = $job.id; startTs = $job.startTs; endTs = $job.endTs; provider = $job.provider } }
    })
    network = @(foreach ($hostName in $endpoints.Keys | Sort-Object) { @{ host = $hostName; samples = @(& $sampleSeries $endpoints[$hostName] -PreferFailures) } })
    bandwidth = @(& $sampleSeries $bandwidth)
    slowJobs = @(foreach ($job in $slow) {
      $median = if ($job.model) { $rates[$job.model] }
      $start = $job.startTs ?? $job.requestedTs ?? $job.ts
      $end = $job.endTs ?? $job.ts
      $during = @(& $sampleWindow $system $start $end)
      $near = @(& $sampleWindow $network ($start - 600000) ($end + 600000))
      @{ jobId = $job.id; tier = $job.tier; model = $job.model; totalMs = $job.elapsedMs; causes = @(Get-CrewSlowCause -Job $job -ModelMedian $median -System $during -Network $near -Cfg $cfg) }
    })
    scorecard = @(foreach ($entry in $scorecard.entries) {
      @{
        model = $entry.model; category = $entry.category; jobs = $entry.jobs; acceptanceRate = $entry.acceptanceRate
        cleanRate = $entry.cleanRate; guardViolationsPerJob = $entry.guardViolationsPerJob; escalationRate = $entry.escalationRate
        medianMs = $entry.medianTotalMs; medianTokensPerSec = $entry.medianTokensPerSec; verdict = $entry.verdict
      }
    })
  }
  if ($script:CrewDashboardAnalyticsCache.Count -ge 24) {
    $oldest = $script:CrewDashboardAnalyticsCache.Keys | Sort-Object { $script:CrewDashboardAnalyticsCache[$_].generatedTs } | Select-Object -First 1
    $script:CrewDashboardAnalyticsCache.Remove($oldest)
  }
  $script:CrewDashboardAnalyticsCache[$cacheKey] = $analytics
  return $analytics
}

function Get-CrewAnalysis([string]$Since = '7d') {
  $cutoff = Get-CrewAnalyticsCutoff $Since ([DateTimeOffset]::UtcNow)
  $events = @(Read-CrewAnalyticsStream 'events' $cutoff)
  $jobs = @(Get-CrewAnalyticsJob $events | Where-Object { $_.ts -ge $cutoff })
  $tiers = @{}; $tierTiming = @{}; $providers = @{}; $models = @{}; $phaseValues = @{}; $phases = @{}
  foreach ($group in $jobs | Where-Object tier | Group-Object -Property tier) {
    $tiers[$group.Name] = Get-CrewTiming $group.Group.totalMs
    $tierTiming[$group.Name] = Get-CrewTiming $group.Group.elapsedMs
  }
  foreach ($group in $jobs | Where-Object provider | Group-Object -Property provider) { $providers[$group.Name] = Get-CrewTiming $group.Group.totalMs }
  foreach ($group in $jobs | Where-Object model | Group-Object -Property model) { $models[$group.Name] = Get-CrewQuantile $group.Group.tokensPerSec 0.5 }
  foreach ($job in $jobs) {
    foreach ($phase in $job.phases.Keys) {
      if (-not $phaseValues.ContainsKey($phase)) { $phaseValues[$phase] = [Collections.Generic.List[object]]::new() }
      $phaseValues[$phase].Add($job.phases[$phase])
    }
  }
  foreach ($phase in $phaseValues.Keys) { $phases[$phase] = Get-CrewQuantile $phaseValues[$phase] 0.5 }
  $slow = @($jobs | Where-Object {
    if ($_.tier -and $null -ne $_.totalMs) {
      $timing = $tierTiming[$_.tier]
      $_.elapsedMs -gt $timing.p90 -or $_.elapsedMs -gt 2 * $timing.median
    }
  } | Sort-Object -Property elapsedMs -Descending | Select-Object -First 10)
  $cfg = Read-CrewConfig
  $slowest = @(if ($slow.Count) {
    $first = ($slow | ForEach-Object { $_.startTs ?? $_.requestedTs ?? $_.ts } | Measure-Object -Minimum).Minimum
    $system = @(Read-CrewAnalyticsStream 'system' $first)
    $network = @(Read-CrewAnalyticsStream 'network' ([math]::Max(0L, $first - 600000)))
    foreach ($job in $slow) {
      $modelMedian = if ($job.model) { $models[$job.model] }
      @{
        id = $job.id; tier = $job.tier; model = $job.model; provider = $job.provider; totalMs = $job.elapsedMs
        causes = @(Get-CrewSlowCause -Job $job -ModelMedian $modelMedian -System $system -Network $network -Cfg $cfg)
      }
    }
  })
  $cancelled = @($jobs | Where-Object status -eq 'cancelled').Count
  return @{
    since = $Since; jobs = $jobs.Count; cancelled = $cancelled; providers = $providers; tiers = $tiers; queueWaitMs = Get-CrewTiming $jobs.queueWaitMs
    phases = $phases; tokensPerSecByModel = $models; slowest = $slowest
    failureRate = if ($jobs.Count -gt $cancelled) { @($jobs | Where-Object { $_.status -in 'failed', 'timeout', 'lost' }).Count / ($jobs.Count - $cancelled) }
    requeueRate = if ($jobs.Count) { @($jobs | Where-Object requeued).Count / $jobs.Count }
  }
}

function Get-CrewJobAnalysis([string]$Id) {
  $events = @(Read-CrewAnalyticsStream 'events' | Where-Object jobId -eq $Id | Sort-Object -Property ts -Stable)
  $record = Read-CrewJobs | Where-Object id -eq $Id | Select-Object -First 1
  if (-not $record -and -not $events.Count) { throw 'Unknown job ID.' }
  $job = ConvertTo-CrewAnalyticsJob $record $events
  $firstEvent = $events | Select-Object -First 1
  $lastWorkEvent = $events | Where-Object type -ne 'job.reviewed' | Select-Object -Last 1
  $first = $firstEvent.ts ?? $job.requestedTs ?? $job.startTs
  $last = $job.endTs ?? $lastWorkEvent.ts ?? $job.startTs ?? $first
  $timeline = @(foreach ($telemetryEvent in $events) { $telemetryEvent + @{ offsetMs = $telemetryEvent.ts - $first } })
  $bars = @(foreach ($telemetryEvent in $timeline | Where-Object type -eq 'phase.end') {
    @{ name = $telemetryEvent.name; offsetMs = $telemetryEvent.offsetMs - $telemetryEvent.durationMs; durationMs = $telemetryEvent.durationMs }
  })
  if (-not $bars.Count) { $bars = @(foreach ($phase in $job.phases.Keys) { @{ name = $phase; offsetMs = $null; durationMs = $job.phases[$phase] } }) }
  $system = @(); $network = @()
  if ($null -ne $first) {
    $from = [math]::Max(0L, $first - 600000); $to = $last + 600000
    $system = @(Read-CrewAnalyticsStream 'system' $from | Where-Object ts -le $to | Sort-Object -Property ts)
    $network = @(Read-CrewAnalyticsStream 'network' $from | Where-Object ts -le $to | Sort-Object -Property ts)
  }
  return @{ id = $Id; job = $job; timeline = $timeline; phaseBars = $bars; system = $system; network = $network }
}

function Get-CrewWeeklyAnalysis($Jobs, $Cfg) {
  $providers = @{}
  foreach ($group in $Jobs | Where-Object provider | Group-Object -Property provider) {
    $providers[$group.Name] = (Get-CrewAcceptance $group.Group) + @{
      jobs = $group.Count; totalMs = 0 + ($group.Group | Measure-Object -Property totalMs -Sum).Sum
      tokens = 0 + ($group.Group | Measure-Object -Property tokens -Sum).Sum
    }
  }
  $local = @($Jobs | Where-Object { $_.actualProvider -eq 'ollama' -and $null -ne $_.startTs -and $_.status -in 'done', 'failed', 'timeout' })
  $localPending = @($Jobs | Where-Object { $_.status -in 'queued', 'refused' -and 'ollama' -in $_.requestedProvider, $_.provider })
  $usage = @{}
  foreach ($provider in 'claude', 'codex') {
    $current = if ($provider -eq 'claude') { Get-ClaudeUsage } else { Get-CodexUsage }
    $pace = Get-CrewWeeklyPace $current $Cfg
    $usage[$provider] = @{ weeklyPct = $current.weekly; pacePct = $pace.elapsedPct; overPace = $pace.overPace }
  }
  return @{
    jobs = $Jobs.Count; providers = $providers; usage = $usage
    localJobs = $local.Count; localQueuedOrRefused = $localPending.Count; localShare = if ($Jobs.Count) { $local.Count / $Jobs.Count } else { 0 }
    estimatedCodexTimeSavedMs = 0 + ($local | Measure-Object -Property totalMs -Sum).Sum
  }
}

function Select-CrewExportField($InputRow, [string[]]$Metrics, [string[]]$Names, [string[]]$ModelLabels) {
  $row = [ordered]@{}
  foreach ($key in $Metrics) {
    $value = $InputRow.$key
    if ($value -is [long] -or $value -is [int] -or $value -is [double] -or $value -is [bool]) { $row[$key] = $value }
  }
  foreach ($key in $Names) {
    $value = $InputRow.$key
    if ($value -is [string]) {
      $row[$key] = if ($key -in 'model', 'name' -and $value -cnotin $ModelLabels) { 'other' } else { $value }
    }
  }
  return $row
}

function Select-CrewExportJobField($InputRow, [string[]]$ModelLabels) {
  $row = Select-CrewExportField -InputRow $InputRow -Metrics @('ts', 'totalMs', 'queueWaitMs', 'tokens', 'tokensPerSec', 'outOfScope',
    'bomStripped', 'attempts', 'exitCode', 'filesChanged', 'linesAdded', 'linesRemoved', 'categoryInferred', 'testsPassed') -Names @('id', 'jobId', 'model') -ModelLabels $ModelLabels
  $tiers = @('local', 'local-plus', 'bulk', 'standard', 'review', 'hard')
  $allowed = @{
    tier = $tiers; fallbackFrom = $tiers; provider = @('ollama', 'codex', 'claude')
    category = @('docs', 'tests', 'feature', 'bugfix', 'refactor', 'review', 'summary', 'research')
    mode = @('read', 'review', 'write', 'write-inplace'); result = @('accepted', 'accepted-with-fixes', 'rejected')
    status = @('starting', 'running', 'queued', 'done', 'failed', 'timeout', 'lost', 'refused', 'cancelled')
  }
  foreach ($key in $allowed.Keys) { if ($InputRow.$key -is [string] -and $InputRow.$key -cin $allowed[$key]) { $row[$key] = $InputRow.$key } }
  return $row
}

function Export-CrewAnalysis([string]$Path, [long]$Cutoff, $Events, $Jobs) {
  $phaseNames = @('lock_wait', 'routing', 'prompt_build', 'worktree_create', 'model_ensure', 'worker_run', 'collect', 'guard_check', 'patch_write')
  $modelLabels = @(foreach ($tier in (Read-CrewConfig).tiers.PSObject.Properties.Value) {
    if ($tier.model) { $tier.model }
    if ($tier.baseModel) { $tier.baseModel }
  })
  $bundle = @{
    jobs = @(foreach ($job in $Jobs) {
      $row = Select-CrewExportJobField $job $modelLabels
      $row.phases = Select-CrewExportField -InputRow $job.phases -Metrics $phaseNames -Names @()
      $row.verdict = Select-CrewExportJobField @{ result = $job.result; testsPassed = $job.testsPassed; ts = $job.verdictTs }
      $row.Remove('result'); $row.Remove('testsPassed')
      $row
    })
    events = @(foreach ($telemetryEvent in $Events) {
      if ($telemetryEvent.type -cnotin 'job.requested', 'job.queued', 'job.dispatched', 'job.started', 'job.ended', 'job.cancelled', 'job.reviewed', 'phase.end') { continue }
      $row = Select-CrewExportJobField $telemetryEvent $modelLabels
      $row.type = $telemetryEvent.type
      if ($telemetryEvent.type -eq 'phase.end' -and $telemetryEvent.name -cin $phaseNames) {
        $row.phase = $telemetryEvent.name
        if ($telemetryEvent.durationMs -is [long] -or $telemetryEvent.durationMs -is [int]) { $row.durationMs = $telemetryEvent.durationMs }
      }
      foreach ($key in 'ollamaPsBefore', 'ollamaPsAfter') {
        if ($null -ne $telemetryEvent.$key) {
          $row[$key] = @(foreach ($sample in $telemetryEvent.$key) { Select-CrewExportField -InputRow $sample -Metrics @('sizeMB', 'vramMB') -Names @('name') -ModelLabels $modelLabels })
        }
      }
      $row
    })
    system = @(foreach ($sample in Read-CrewAnalyticsStream 'system' $Cutoff) {
      $row = Select-CrewExportField -InputRow $sample -Metrics @('ts', 'cpuPct', 'ramUsedMB', 'ramTotalMB', 'runningJobs') -Names @('jobId')
      $row.gpu = Select-CrewExportField -InputRow $sample.gpu -Metrics @('utilPct', 'vramUsedMB', 'vramTotalMB', 'tempC', 'powerW', 'powerLimited') -Names @()
      $row.power = Select-CrewExportField -InputRow $sample.power -Metrics @('onAC', 'batteryPct') -Names @()
      $row.diskFreeGB = Select-CrewExportField -InputRow $sample.diskFreeGB -Metrics @('crew', 'repo') -Names @()
      $row.ollama = (Select-CrewExportField -InputRow $sample.ollama -Metrics @('up') -Names @()) + @{
        loaded = @(foreach ($model in $sample.ollama.loaded) { Select-CrewExportField -InputRow $model -Metrics @('sizeMB', 'vramMB') -Names @('name') -ModelLabels $modelLabels })
      }
      $row
    })
    network = @(foreach ($sample in Read-CrewAnalyticsStream 'network' $Cutoff) {
      $row = Select-CrewExportField -InputRow $sample -Metrics @('ts', 'offline') -Names @('jobId')
      $row.endpoints = @(foreach ($endpoint in $sample.endpoints) { Select-CrewExportField -InputRow $endpoint -Metrics @('dnsMs', 'tcpMs', 'ttfbMs', 'ok') -Names @() })
      $row.bandwidth = Select-CrewExportField -InputRow $sample.bandwidth -Metrics @('bytes', 'ms', 'mbps') -Names @()
      $row
    })
  }
  $extension = [IO.Path]::GetExtension($Path)
  if ($extension -notin '.zip', '.json') { throw 'Export path must end in .zip or .json.' }
  $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
  $text = $bundle | ConvertTo-Json -Depth 12
  if ($extension -eq '.zip') {
    $file = [IO.File]::Create($target)
    try {
      $zip = [IO.Compression.ZipArchive]::new($file, 'Create', $true)
      try {
        $writer = [IO.StreamWriter]::new($zip.CreateEntry('telemetry.json').Open(), [Text.UTF8Encoding]::new($false))
        try { $writer.Write($text) } finally { $writer.Dispose() }
      } finally { $zip.Dispose() }
    } finally { $file.Dispose() }
  } else { Write-CrewFileAtomic -Path $target -Text $text }
  return @{ path = $Path; jobs = $Jobs.Count; events = $Events.Count }
}

function Get-CrewAnalyticsReport([string]$Mode, [string]$Since, [string]$Job, [string]$Export) {
  $now = [DateTimeOffset]::UtcNow
  $cutoff = Get-CrewAnalyticsCutoff $Since $now
  if ($Mode -eq 'Job') { return Get-CrewJobAnalysis $Job }
  if ($Mode -eq 'Summary') { return Get-CrewAnalysis -Since $Since }
  $historyCutoff = if ($Mode -eq 'Scorecard') { $now.AddDays(-30).ToUnixTimeMilliseconds() } else { $cutoff }
  $events = @(Read-CrewAnalyticsStream 'events' ([math]::Min($historyCutoff, $cutoff)))
  $all = @(Get-CrewAnalyticsJob $events)
  $jobs = @($all | Where-Object ts -ge $cutoff)
  switch ($Mode) {
    'Scorecard' { Get-CrewScorecard -Jobs $jobs -History @($all | Where-Object ts -ge $historyCutoff) -Cfg (Read-CrewConfig) }
    'Weekly' { Get-CrewWeeklyAnalysis $jobs (Read-CrewConfig) }
    'Export' { Export-CrewAnalysis -Path $Export -Cutoff $cutoff -Events $events -Jobs $jobs }
  }
}

function Format-CrewAnalyticsPercent($Fraction) {
  if ($null -eq $Fraction) { return 'n/a' }
  return '{0:P1}' -f $Fraction
}

function Format-CrewWeeklyAnalytics {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Preserves the function name used by crew-analyze.ps1.')]
  param($Report, [string]$Since)
  "# Crew weekly report ($Since)"
  ''
  '| Provider | Jobs | Total ms | Tokens | Acceptance |'
  '| --- | ---: | ---: | ---: | ---: |'
  foreach ($provider in $Report.providers.Keys | Sort-Object) {
    $stats = $Report.providers[$provider]
    "| $provider | $($stats.jobs) | $($stats.totalMs) | $($stats.tokens) | $(Format-CrewAnalyticsPercent $stats.acceptanceRate) |"
  }
  ''
  '## Usage vs Pace'
  foreach ($provider in 'claude', 'codex') {
    $usage = $Report.usage[$provider]
    $used = if ($null -ne $usage.weeklyPct) { $usage.weeklyPct / 100 }
    $pace = if ($null -ne $usage.pacePct) { $usage.pacePct / 100 }
    '- {0}: {1} used; {2} pace.' -f $provider, (Format-CrewAnalyticsPercent $used), (Format-CrewAnalyticsPercent $pace)
  }
  ''
  '## Local Work'
  "- $($Report.localJobs) of $($Report.jobs) jobs ($(Format-CrewAnalyticsPercent $Report.localShare)) ran on Ollama."
  "- Queued or refused local requests: $($Report.localQueuedOrRefused)."
  "- Estimated Codex time saved: $($Report.estimatedCodexTimeSavedMs) ms."
}
