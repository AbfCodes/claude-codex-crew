# Shared helpers for the Codex crew scripts. Dot-source it: . (Join-Path $PSScriptRoot 'crew-lib.ps1')
# Holds job records, usage readings (Claude and Codex) and the routing mode.

$script:CrewDir = $PSScriptRoot
$script:RunsDir = Join-Path $PSScriptRoot 'runs'
$script:ClaudeUsageFile = Join-Path $PSScriptRoot 'claude-usage.json'
$script:CodexLimitFile = Join-Path $PSScriptRoot 'codex-limited.json'

function Read-CrewConfig {
  $cfg = Get-Content -LiteralPath (Join-Path $script:CrewDir 'crew.json') -Raw | ConvertFrom-Json
  if ($null -eq $cfg.maxLocalConcurrent) { $cfg | Add-Member -NotePropertyName maxLocalConcurrent -NotePropertyValue 1 -Force }
  return $cfg
}

function Get-CrewTierProvider($Cfg, [string]$Tier) {
  if ($Cfg.tiers.$Tier.provider -eq 'ollama') { return 'ollama' }
  return 'codex'
}

function Get-CrewOllamaUrl($Cfg) {
  $url = if ($env:OLLAMA_HOST) { $env:OLLAMA_HOST } elseif ($Cfg.ollamaUrl) { $Cfg.ollamaUrl } else { 'http://127.0.0.1:11434' }
  if ($url -notmatch '^https?://') { $url = "http://$url" }
  return $url.TrimEnd('/')
}

function Test-OllamaReady($Cfg) {
  try {
    $tags = Invoke-RestMethod -Uri "$(Get-CrewOllamaUrl $Cfg)/api/tags" -ConnectionTimeoutSeconds 3 -OperationTimeoutSeconds 3 -ErrorAction Stop
    if ($null -ne $tags.models) { return ,@($tags.models | ForEach-Object { $_.name }) }
  } catch { }
  return $null
}

function Invoke-CrewOllama($Cfg, [string[]]$Arguments) {
  $ollama = Get-Command ollama -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $ollama) { throw 'Ollama CLI not found on PATH.' }
  $previous = $env:OLLAMA_HOST
  try {
    $env:OLLAMA_HOST = Get-CrewOllamaUrl $Cfg
    $output = & $ollama.Source @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "ollama $($Arguments[0]) $($Arguments[1]) failed: $output" }
  } finally { $env:OLLAMA_HOST = $previous }
}

function Initialize-CrewLocalModel($Cfg, $Tier, $Models) {
  if ($Tier.model -in $Models) { return }
  if ($Tier.baseModel -notin $Models) { throw "Ollama model $($Tier.baseModel) is missing. Run: ollama pull $($Tier.baseModel)" }
  $modelfile = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::WriteAllText($modelfile, "FROM $($Tier.baseModel)`nPARAMETER num_ctx $($Tier.contextTokens)`n")
    Invoke-CrewOllama $Cfg @('create', $Tier.model, '-f', $modelfile)
  } finally { Remove-Item -LiteralPath $modelfile }
}

function Get-CrewLocalFallback($Cfg, [string]$Tier, [string]$Mode, $Codex, [bool]$CodexOut) {
  if (-not $Cfg.routing.localFallback -or $Mode -eq 'review') { return }
  $target = if ($Tier -eq 'bulk' -and ($CodexOut -or $Codex.fiveHour -ge $Cfg.routing.codexSaverAt -or $Codex.weekly -ge $Cfg.routing.codexSaverAt)) { 'local' }
            elseif ($Tier -eq 'standard' -and $CodexOut) { 'local-plus' }
  if ($target -and (Get-CrewTierProvider $Cfg $target) -eq 'ollama') { return $target }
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
  $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
  $sessions = Join-Path $codexHome 'sessions'
  # Logs live in sessions/yyyy/MM/dd; look back a week instead of walking every folder.
  $files = @()
  for ($i = 0; $i -lt 8 -and $files.Count -lt 5; $i++) {
    $day = (Get-Date).AddDays(-$i)
    $p = Join-Path $sessions $day.ToString('yyyy') $day.ToString('MM') $day.ToString('dd')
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
    'normal' { 'Use Codex for larger work. Claude plans, briefs, reviews and integrates.' }
    'claude-saver' { 'Claude is at or past 60% and keeps the last 15% for steering. Only plan, write briefs, review and apply patches. Delegate other work to local models or Codex. Keep replies short; use Haiku or Sonnet helpers only.' }
    'claude-critical' { 'Claude is in its steering reserve (85% or more). Only review finished Codex jobs, apply or reject patches, write short briefs, and queue work with -Queue. No hands-on work or long explanations. Save a handoff note with crew-usage.ps1 -Handoff before the window runs out, and tell the user when Claude resets.' }
    'codex-out' { 'Codex is at its limit. Queue Codex-only work with -Queue, or use Claude if it has room.' }
    'codex-saver' { 'Codex is getting low. Prefer local models or the bulk tier, and run reviews only for risky changes. The hard tier is blocked until it resets.' }
    'both-low' { 'Claude is in its steering reserve (85% or more) and Codex is at its limit. Only review finished Codex jobs, apply or reject patches, write short briefs, and queue work with -Queue. No hands-on work or long explanations. Save a handoff note with crew-usage.ps1 -Handoff before the window runs out, and tell the user both reset times.' }
  }
  [pscustomobject]@{ mode = $mode; advice = $advice; claudeMax = $claudeMax; codexMax = $codexMax; codexOut = $codexOut
                     codexResets = (Get-CodexResetTime $Codex $Cfg) }
}

function Enter-CrewLock([string]$Name, [int]$TimeoutMs) {
  $locks = Join-Path $script:CrewDir 'locks'
  $null = [IO.Directory]::CreateDirectory($locks)
  $path = Join-Path $locks "$Name.lock"
  $timer = [Diagnostics.Stopwatch]::StartNew()
  do {
    try { return [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] {
      $remaining = $TimeoutMs - $timer.ElapsedMilliseconds
      if ($remaining -le 0) { break }
      Start-Sleep -Milliseconds ([Math]::Min(100, $remaining))
    }
  } while ($timer.ElapsedMilliseconds -lt $TimeoutMs)
  throw [TimeoutException]::new("Timed out waiting for the $Name lock: $path")
}

function Exit-CrewLock($Stream) { $Stream.Dispose() }

function Test-CrewDispatcherRunning {
  try { $lock = Enter-CrewLock 'dispatcher' 0 }
  catch [TimeoutException] { return $true }
  Exit-CrewLock $lock
  return $false
}

function Get-PwshPath {
  if ($IsWindows) { return Join-Path $PSHOME 'pwsh.exe' }
  return Join-Path $PSHOME 'pwsh'
}

# Detach the dispatcher so it can outlive the session that queued the job.
function Start-CrewDispatcher {
  if (Test-CrewDispatcherRunning) { return 'running' }
  $snapshot = @{}
  foreach ($key in 'PATH', 'HOME', 'CODEX_HOME', 'CLAUDE_CONFIG_DIR') {
    $value = [Environment]::GetEnvironmentVariable($key)
    if ($null -ne $value) { $snapshot[$key] = $value }
  }
  $envFile = Join-Path $script:CrewDir 'dispatcher-env.json'
  if ($env:OLLAMA_HOST) { $snapshot.OLLAMA_HOST = Get-CrewOllamaUrl (Read-CrewConfig) }
  $pending = "$envFile.$PID.tmp"
  $snapshot | ConvertTo-Json | Set-Content -LiteralPath $pending -Encoding utf8
  [IO.File]::Move($pending, $envFile, $true)
  $pwsh = Get-PwshPath
  $script = Join-Path $script:CrewDir 'codex-dispatch.ps1'
  if ($IsWindows) {
    $cmd = "`"$pwsh`" -NoProfile -WindowStyle Hidden -File `"$script`""
    $null = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd; CurrentDirectory = $script:CrewDir }
  }
  elseif ($IsLinux -and (Get-Command setsid -CommandType Application -ErrorAction SilentlyContinue)) {
    & /bin/sh -c 'setsid -f "$1" -NoProfile -File "$2" </dev/null >/dev/null 2>&1' sh $pwsh $script
  }
  else {
    & /bin/sh -c 'nohup "$1" -NoProfile -File "$2" </dev/null >/dev/null 2>&1 &' sh $pwsh $script
  }
  return 'started'
}

function Stop-CrewProcessTree($Process) {
  try { $Process.Kill($true) } catch { }
}

function Get-CodexLaunch {
  if ($IsWindows) {
    $node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($node) {
      $candidates = @()
      $cmd = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($cmd.Source) {
        $dir = Split-Path $cmd.Source
        $candidates += Join-Path $dir 'node_modules' '@openai' 'codex' 'bin' 'codex.js'
        $candidates += Join-Path $dir 'codex.js'
      }
      if ($env:APPDATA) { $candidates += Join-Path $env:APPDATA 'npm' 'node_modules' '@openai' 'codex' 'bin' 'codex.js' }
      foreach ($entry in $candidates) {
        if (Test-Path -LiteralPath $entry -PathType Leaf) { return @{ FilePath = $node.Source; PrefixArgs = @($entry) } }
      }
      if (Get-Command npm.cmd -ErrorAction SilentlyContinue) {
        $root = & npm.cmd root -g 2>$null
        if ($LASTEXITCODE -eq 0 -and $root) {
          $entry = Join-Path $root '@openai' 'codex' 'bin' 'codex.js'
          if (Test-Path -LiteralPath $entry -PathType Leaf) { return @{ FilePath = $node.Source; PrefixArgs = @($entry) } }
        }
      }
    }
    $exe = Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  }
  else { $exe = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 }
  if ($exe) { return @{ FilePath = $exe.Source; PrefixArgs = @() } }
  throw 'Codex CLI not found. Install with Node.js and npm install -g @openai/codex, or brew install codex on macOS. Then run: codex login'
}

function Format-Pct($Value) { if ($null -eq $Value) { '?' } else { '{0:0}%' -f $Value } }
function Format-At($When) { if (-not $When) { '?' } elseif (([datetime]$When).Date -eq (Get-Date).Date) { ([datetime]$When).ToString('HH:mm') } else { ([datetime]$When).ToString('ddd HH:mm') } }
