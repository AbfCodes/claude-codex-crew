# Shared helpers for the Codex crew scripts. Dot-source it: . "$PSScriptRoot\crew-lib.ps1"
# Holds job records, usage readings (Claude and Codex) and the routing mode.

$script:CrewDir = $PSScriptRoot
$script:RunsDir = Join-Path $PSScriptRoot 'runs'
$script:ClaudeUsageFile = Join-Path $PSScriptRoot 'claude-usage.json'
$script:CodexLimitFile = Join-Path $PSScriptRoot 'codex-limited.json'

function Read-CrewConfig {
  Get-Content -LiteralPath (Join-Path $script:CrewDir 'crew.json') -Raw | ConvertFrom-Json
}

function Read-CrewJobs {
  Get-ChildItem -LiteralPath $script:RunsDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
    $f = Join-Path $_.FullName 'job.json'
    if (Test-Path -LiteralPath $f) {
      try {
        $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -DateKind String
        $j | Add-Member -NotePropertyName dir -NotePropertyValue $_.FullName -Force
        $j
      } catch { }
    }
  }
}

function Test-JobAlive($Job) {
  if ($Job.status -notin 'starting', 'running') { return $false }
  if (-not $Job.runnerPid) { return $false }
  return [bool](Get-Process -Id $Job.runnerPid -ErrorAction SilentlyContinue)
}

function ConvertFrom-Epoch($Seconds) {
  if (-not $Seconds) { return $null }
  return [DateTimeOffset]::FromUnixTimeSeconds([int64]$Seconds).LocalDateTime
}

# A window whose reset time has passed counts as empty, so routing returns to normal
# on its own after a reset, even before fresh numbers arrive.
function Get-EffectivePercent($Percent, $ResetsAt) {
  if ($null -eq $Percent) { return $null }
  if ($ResetsAt -and ([datetime]$ResetsAt) -lt (Get-Date)) { return 0 }
  return [double]$Percent
}

# Codex writes its exact plan limits into each saved session log after every turn.
function Get-CodexUsage {
  $result = [ordered]@{ fiveHour = $null; fiveHourResets = $null; weekly = $null; weeklyResets = $null
                        reached = $null; limitedUntil = $null; asOf = $null }
  $dir = Join-Path $env:USERPROFILE '.codex\sessions'
  # Logs live in sessions\yyyy\MM\dd; look back a week instead of walking every folder.
  $files = @()
  for ($i = 0; $i -lt 8 -and $files.Count -lt 5; $i++) {
    $p = Join-Path $dir ((Get-Date).AddDays(-$i).ToString('yyyy\\MM\\dd'))
    if (Test-Path -LiteralPath $p) { $files += @(Get-ChildItem -LiteralPath $p -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue) }
  }
  $files = $files | Sort-Object LastWriteTime -Descending | Select-Object -First 5
  foreach ($f in $files) {
    $hit = Select-String -LiteralPath $f.FullName -Pattern '"rate_limits":{' -SimpleMatch | Select-Object -Last 1
    if (-not $hit) { continue }
    try {
      $evt = $hit.Line | ConvertFrom-Json -DateKind String
      $rl = $evt.payload.rate_limits
      $result.fiveHourResets = ConvertFrom-Epoch $rl.primary.resets_at
      $result.weeklyResets = ConvertFrom-Epoch $rl.secondary.resets_at
      $result.fiveHour = Get-EffectivePercent $rl.primary.used_percent $result.fiveHourResets
      $result.weekly = Get-EffectivePercent $rl.secondary.used_percent $result.weeklyResets
      $result.reached = $rl.rate_limit_reached_type
      $result.asOf = ([datetime]$evt.timestamp).ToLocalTime()
      if ($result.reached) {
        # "reached" in an old log stops counting once the window it refers to has reset.
        $soonest = @($result.fiveHourResets, $result.weeklyResets) | Where-Object { $_ -and $_ -gt (Get-Date) } | Sort-Object | Select-Object -First 1
        if (-not $soonest) { $result.reached = $null }
      }
      break
    } catch { }
  }
  if (Test-Path -LiteralPath $script:CodexLimitFile) {
    try {
      $mark = Get-Content -LiteralPath $script:CodexLimitFile -Raw | ConvertFrom-Json -DateKind String
      if ([datetime]$mark.until -gt (Get-Date)) { $result.limitedUntil = [datetime]$mark.until }
    } catch { }
  }
  return [pscustomobject]$result
}

# Called by the runner when Codex reports that a limit was hit.
function Set-CodexLimited([datetime]$Until, [string]$Reason) {
  [ordered]@{ until = $Until.ToString('s'); reason = $Reason; at = (Get-Date).ToString('s') } |
    ConvertTo-Json | Set-Content -LiteralPath $script:CodexLimitFile -Encoding utf8
}

# Claude's numbers come from the status line (terminal sessions) or from Claude itself
# reading the app's usage card (desktop sessions), saved by crew-usage.ps1 -SetClaude5h.
function Get-ClaudeUsage {
  $result = [ordered]@{ fiveHour = $null; fiveHourResets = $null; weekly = $null; weeklyResets = $null; asOf = $null; source = $null }
  if (Test-Path -LiteralPath $script:ClaudeUsageFile) {
    try {
      $u = Get-Content -LiteralPath $script:ClaudeUsageFile -Raw | ConvertFrom-Json -DateKind String
      $result.fiveHourResets = if ($u.fiveHourResets) { ([datetime]$u.fiveHourResets).ToLocalTime() } else { $null }
      $result.weeklyResets = if ($u.weeklyResets) { ([datetime]$u.weeklyResets).ToLocalTime() } else { $null }
      $result.fiveHour = Get-EffectivePercent $u.fiveHour $result.fiveHourResets
      $result.weekly = Get-EffectivePercent $u.weekly $result.weeklyResets
      $result.asOf = if ($u.asOf) { [datetime]$u.asOf } else { $null }
      $result.source = $u.source
    } catch { }
  }
  return [pscustomobject]$result
}

function Save-ClaudeUsage($FiveHour, $FiveHourResets, $Weekly, $WeeklyResets, [string]$Source) {
  $toIso = { param($v) if ($v) { ([datetime]$v).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null } }
  [ordered]@{
    fiveHour = $FiveHour; fiveHourResets = (& $toIso $FiveHourResets)
    weekly = $Weekly; weeklyResets = (& $toIso $WeeklyResets)
    asOf = (Get-Date).ToString('s'); source = $Source
  } | ConvertTo-Json | Set-Content -LiteralPath $script:ClaudeUsageFile -Encoding utf8
}

function Test-CodexLimited($Codex, $Cfg) {
  if ($Codex.limitedUntil -or $Codex.reached) { return $true }
  $stop = [double]$Cfg.routing.codexStopAt
  return (($Codex.fiveHour -ge $stop) -or ($Codex.weekly -ge $stop))
}

# When Codex will be usable again: the weekly reset if the week is used up, else the 5-hour reset.
function Get-CodexResetTime($Codex, $Cfg) {
  if ($Codex.limitedUntil) { return $Codex.limitedUntil }
  if ($Codex.weekly -ge [double]$Cfg.routing.codexStopAt -and $Codex.weeklyResets -gt (Get-Date)) { return $Codex.weeklyResets }
  if ($Codex.fiveHourResets -gt (Get-Date)) { return $Codex.fiveHourResets }
  return $null
}

# The routing mode every session follows. Worst condition wins.
function Get-CrewMode($Claude, $Codex, $Cfg) {
  $r = $Cfg.routing
  $claudeMax = (@($Claude.fiveHour, $Claude.weekly) | Where-Object { $null -ne $_ } | Measure-Object -Maximum).Maximum
  $codexMax = (@($Codex.fiveHour, $Codex.weekly) | Where-Object { $null -ne $_ } | Measure-Object -Maximum).Maximum
  $codexOut = Test-CodexLimited $Codex $Cfg
  $claudeCritical = $claudeMax -ge [double]$r.claudeCriticalAt
  $mode = if ($codexOut -and $claudeCritical) { 'both-low' }
          elseif ($claudeCritical) { 'claude-critical' }
          elseif ($codexOut) { 'codex-out' }
          elseif ($claudeMax -ge [double]$r.claudeSaverAt) { 'claude-saver' }
          elseif ($codexMax -ge [double]$r.codexSaverAt) { 'codex-saver' }
          else { 'normal' }
  $advice = switch ($mode) {
    'normal' { 'Codex-first as usual. Claude plans, briefs, reviews and integrates.' }
    'claude-saver' { 'Claude is at or past 60% and keeps the last 15% for steering. Only plan, write briefs, review and apply patches. Send all other work to Codex. Keep replies short; use Haiku or Sonnet helpers only.' }
    'claude-critical' { 'Claude is in its steering reserve (85% or more). Only review finished Codex jobs, apply or reject patches, write short briefs, and queue work with -Queue. No hands-on work or long explanations. Save a handoff note with crew-usage.ps1 -Handoff before the window runs out, and tell the user when Claude resets.' }
    'codex-out' { 'Codex is at its limit. Claude does the labour itself, with Sonnet helpers for routine parts. Queue Codex-only work (reviews, bulk jobs) with -Queue; it starts automatically after the reset.' }
    'codex-saver' { 'Codex is getting low. Prefer the bulk tier, run reviews only for risky changes. The hard tier is blocked until it resets.' }
    'both-low' { 'Claude is in its steering reserve (85% or more) and Codex is at its limit. Only review finished Codex jobs, apply or reject patches, write short briefs, and queue work with -Queue. No hands-on work or long explanations. Save a handoff note with crew-usage.ps1 -Handoff before the window runs out, and tell the user both reset times.' }
  }
  [pscustomobject]@{ mode = $mode; advice = $advice; claudeMax = $claudeMax; codexMax = $codexMax; codexOut = $codexOut
                     codexResets = (Get-CodexResetTime $Codex $Cfg) }
}

# Starts the background dispatcher that runs queued jobs, unless one is running already.
# Launched through WMI so it is not tied to the Claude session that queued the job.
function Start-CrewDispatcher {
  $existing = $null
  if ([System.Threading.Mutex]::TryOpenExisting('Local\codex-crew-dispatcher', [ref]$existing)) { $existing.Dispose(); return 'running' }
  # The real install path, not the WindowsApps alias: WMI can't launch app aliases.
  $pwsh = Join-Path $PSHOME 'pwsh.exe'
  $script = Join-Path $script:CrewDir 'codex-dispatch.ps1'
  $cmd = "`"$pwsh`" -NoProfile -WindowStyle Hidden -File `"$script`""
  $null = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd; CurrentDirectory = $script:CrewDir }
  return 'started'
}

# Finds Codex's JavaScript entry point so it can be started with node and given stdin.
function Get-CodexEntry {
  $candidates = @(Join-Path $env:APPDATA 'npm\node_modules\@openai\codex\bin\codex.js')
  $cmd = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmd) { $candidates += Join-Path (Split-Path $cmd.Source) 'node_modules\@openai\codex\bin\codex.js' }
  foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
  throw 'Codex CLI not found. Install it with: npm install -g @openai/codex, then run: codex login'
}

function Format-Pct($Value) { if ($null -eq $Value) { '?' } else { '{0:0}%' -f $Value } }
function Format-At($When) { if (-not $When) { '?' } elseif (([datetime]$When).Date -eq (Get-Date).Date) { ([datetime]$When).ToString('HH:mm') } else { ([datetime]$When).ToString('ddd HH:mm') } }
