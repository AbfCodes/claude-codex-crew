#Requires -Version 7.5
[CmdletBinding()]
param([int]$Minutes = 0)

. (Join-Path $PSScriptRoot 'crew-lib.ps1')

function ConvertFrom-CodexUsage($Limits, [datetime]$AsOf) {
  $windows = @($Limits.primary, $Limits.secondary)
  $session = $windows | Where-Object windowDurationMins -eq 300 | Select-Object -First 1
  $week = $windows | Where-Object windowDurationMins -eq 10080 | Select-Object -First 1
  if ($null -eq $session.usedPercent -or $null -eq $week.usedPercent) { return }
  @{
    fiveHour = $session.usedPercent; weekly = $week.usedPercent
    fiveHourResets = $(if ($session.resetsAt) { [DateTimeOffset]::FromUnixTimeSeconds($session.resetsAt).UtcDateTime.ToString('o') })
    weeklyResets = $(if ($week.resetsAt) { [DateTimeOffset]::FromUnixTimeSeconds($week.resetsAt).UtcDateTime.ToString('o') })
    asOf = $AsOf.ToUniversalTime().ToString('o'); source = 'live'; reached = [bool]$Limits.rateLimitReachedType
  }
}

function ConvertFrom-ClaudeUsageReset([string]$Line, [datetime]$AsOf) {
  $reset = [regex]::Match($Line, '(?i)\bresets\s+([a-z]{3,9}\s+\d{1,2}),\s*(\d{1,2}(?::\d{2})?)\s*([ap]m)\s*\(([^)]+)\)')
  if (-not $reset.Success) { return }
  try {
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($reset.Groups[4].Value.Trim())
    $local = [TimeZoneInfo]::ConvertTimeFromUtc($AsOf.ToUniversalTime(), $zone)
    $clock = $reset.Groups[2].Value
    if ($clock -notlike '*:*') { $clock += ':00' }
    $text = "$($reset.Groups[1].Value) $($local.Year) $clock $($reset.Groups[3].Value)"
    $at = [datetime]::ParseExact($text, [string[]]@('MMM d yyyy h:mm tt', 'MMMM d yyyy h:mm tt'),
      [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None)
    if ($local.Month -eq 12 -and $at.Month -eq 1) { $at = $at.AddYears(1) }
    if ($local.Month -eq 1 -and $at.Month -eq 12) { $at = $at.AddYears(-1) }
    return [TimeZoneInfo]::ConvertTimeToUtc($at, $zone).ToString('o')
  } catch { }
}

function ConvertFrom-ClaudeUsage($Reply, [datetime]$AsOf) {
  if ($null -eq $Reply.num_turns -or $null -eq $Reply.total_cost_usd -or $Reply.num_turns -ne 0 -or $Reply.total_cost_usd -ne 0) {
    return @{ error = 'Claude did not return a zero-cost /usage reading. Retrying in 24 hours.'; pause = $true }
  }
  $reading = @{ asOf = $AsOf.ToUniversalTime().ToString('o'); source = 'live' }
  foreach ($line in ($Reply.result -split '\r?\n')) {
    if ($line -match '^\s*Current session:\s*(\d{1,3})%\s+used\b') {
      $reading.fiveHour = [int]$Matches[1]; $reading.fiveHourResets = ConvertFrom-ClaudeUsageReset $line $AsOf
    } elseif ($line -match '^\s*Current week\s*\(all models\):\s*(\d{1,3})%\s+used\b') {
      $reading.weekly = [int]$Matches[1]; $reading.weeklyResets = ConvertFrom-ClaudeUsageReset $line $AsOf
    }
  }
  if ($null -eq $reading.fiveHour -or $null -eq $reading.weekly) { return @{ error = 'Claude did not return both usage windows.' } }
  return @{ reading = $reading }
}

function Start-UsageTool($Launch, [string[]]$Arguments, [string]$Directory) {
  $info = [Diagnostics.ProcessStartInfo]::new($Launch.FilePath)
  $info.WorkingDirectory = $Directory; $info.UseShellExecute = $false; $info.CreateNoWindow = $true
  $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
  $info.StandardOutputEncoding = $info.StandardErrorEncoding = [Text.Encoding]::UTF8
  foreach ($argument in (@($Launch.PrefixArgs) + $Arguments)) { $info.ArgumentList.Add($argument) }
  [Diagnostics.Process]::Start($info)
}

function Stop-UsageTool($Process) {
  try { if (-not $Process.HasExited) { $Process.Kill($true) } } catch { }
  $Process.Dispose()
}

function Read-CodexUsageReply($Process, [int]$RequestId, $Token) {
  while ($null -ne ($line = $Process.StandardOutput.ReadLineAsync($Token).AsTask().GetAwaiter().GetResult())) {
    try { $reply = ConvertFrom-Json -InputObject $line -Depth 32 -ErrorAction Stop } catch { continue }
    if ($reply.id -eq $RequestId) { return $reply }
  }
}

function Get-LiveCodexUsage($Token, [string]$Version) {
  try { $launch = Get-CodexLaunch -LookupTimeoutSeconds 3 }
  catch { return @{ error = 'Codex CLI is not installed or not on PATH. Once available, run codex login.' } }
  $Token.ThrowIfCancellationRequested()
  if (-not $launch) { return @{ error = 'Codex CLI is not installed or not on PATH.' } }
  $process = Start-UsageTool $launch @('app-server') -Directory $PSScriptRoot
  try {
    $stderr = $process.StandardError.ReadToEndAsync($Token)
    $process.StandardInput.WriteLine((@{ id = 1; method = 'initialize'; params = @{
      clientInfo = @{ name = 'codex-crew'; title = 'Codex crew'; version = $Version }
    } } | ConvertTo-Json -Depth 5 -Compress))
    $init = Read-CodexUsageReply $process 1 -Token $Token
    if ($init -and -not $init.error) {
      $process.StandardInput.WriteLine('{"method":"initialized"}')
      $asOf = [datetime]::UtcNow
      $process.StandardInput.WriteLine('{"id":2,"method":"account/rateLimits/read"}')
      $reply = Read-CodexUsageReply $process 2 -Token $Token
      $reading = ConvertFrom-CodexUsage $reply.result.rateLimits $asOf
      if ($reading) { return @{ reading = $reading } }
    }
    if ("$($init.error.message) $($reply.error.message)" -match 'sign(?:ed)?.?in|log(?:ged)?.?in|not authenticated|authentication|chatgpt account|unauthorized|401' -or
        ($stderr.IsCompletedSuccessfully -and $stderr.Result -match 'sign(?:ed)?.?in|log(?:ged)?.?in|not authenticated|unauthorized|401')) {
      return @{ error = 'Codex is not signed in. Run codex login.' }
    }
    return @{ error = 'Codex did not return both usage windows.' }
  } finally { Stop-UsageTool $process }
}

function Get-LiveClaudeUsage($Token) {
  $command = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $command) { return @{ error = 'Claude CLI is not installed or not on PATH. Once available, run claude and sign in.' } }
  $launch = @{ FilePath = $command.Source; PrefixArgs = @() }
  if ($IsWindows -and $command.Source -match '\.(?:bat|cmd)$') { $launch = @{ FilePath = $env:ComSpec; PrefixArgs = @('/d', '/c', 'claude') } }
  $folder = [IO.Directory]::CreateDirectory((Join-Path $PSScriptRoot 'locks' "usage-claude-$PID"))
  $arguments = @('-p', '/usage', '--output-format', 'json', '--model', 'haiku', '--max-turns', '1')
  try {
    foreach ($noPersistence in $true, $false) {
      $Token.ThrowIfCancellationRequested()
      $extra = if ($noPersistence) { '--no-session-persistence' }
      $process = Start-UsageTool $launch ($arguments + @($extra | Where-Object { $_ })) -Directory $folder.FullName
      try {
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync($Token)
        $stderr = $process.StandardError.ReadToEndAsync($Token)
        $null = $process.WaitForExitAsync($Token).GetAwaiter().GetResult()
        $out = $stdout.GetAwaiter().GetResult(); $err = $stderr.GetAwaiter().GetResult()
        if ($noPersistence -and $process.ExitCode -ne 0 -and "$err $out" -match '(?is)(?:unknown|unrecognized|unexpected|invalid).*--no-session-persistence') { continue }
        try { $reply = ConvertFrom-Json -InputObject $out -Depth 32 -ErrorAction Stop } catch { $reply = $null }
        $asOf = [datetime]::UtcNow
        if (($null -ne $reply.num_turns -and $reply.num_turns -ne 0) -or ($null -ne $reply.total_cost_usd -and $reply.total_cost_usd -ne 0)) {
          return (ConvertFrom-ClaudeUsage $reply $asOf)
        }
        if ("$err $out" -match '(?i)not logged in|not signed in|please (?:log|sign) in|run /login|authentication (?:failed|required)|unauthorized') {
          return @{ error = 'Claude is not signed in. Run claude and sign in.' }
        }
        if ($process.ExitCode -ne 0 -or -not $reply -or $reply.is_error) { return @{ error = 'Claude could not read usage.' } }
        return (ConvertFrom-ClaudeUsage $reply $asOf)
      } finally { Stop-UsageTool $process }
    }
  } finally { try { $folder.Delete() } catch { } }
}

function Clear-CodexUsageMarker($Reading, $Config) {
  if ($Reading.reached -or $Reading.fiveHour -ge $Config.routing.codexStopAt -or $Reading.weekly -ge $Config.routing.codexStopAt) { return }
  try { $registry = Enter-CrewLock -Name registry -TimeoutMs 0 } catch [TimeoutException] { return }
  try {
    $marker = Get-CodexLimitMarker
    if ($marker.at -and ([datetime]$Reading.asOf).ToLocalTime() -gt $marker.at) { [IO.File]::Delete($script:CodexLimitFile) }
  } finally { Exit-CrewLock $registry }
}

function Invoke-CrewUsageRefresh([int]$Interval) {
  try { $lock = Enter-CrewLock -Name 'usage-refresh' -TimeoutMs 0 } catch [TimeoutException] { return }
  try {
    $cfg = Read-CrewConfig
    $prior = Read-CrewUsageFile $script:UsageRefreshFile
    $state = @{ codex = $prior.codex; claude = $prior.claude }
    foreach ($plan in 'codex', 'claude') {
      $before = $state[$plan]; $now = [datetime]::UtcNow
      if (($before.retryAt -and ([datetime]$before.retryAt).ToUniversalTime() -gt $now) -or
          ($before.at -and ([datetime]$before.at).ToUniversalTime().AddMinutes($Interval) -gt $now)) { continue }
      $deadline = [Threading.CancellationTokenSource]::new(20000)
      try {
        $result = if ($plan -eq 'codex') { Get-LiveCodexUsage $deadline.Token $cfg.version } else { Get-LiveClaudeUsage $deadline.Token }
        if ($result.reading) {
          $path = if ($plan -eq 'codex') { $script:CodexUsageFile } else { $script:ClaudeUsageFile }
          Write-CrewFileAtomic -Path $path -Text ($result.reading | ConvertTo-Json)
          if ($plan -eq 'codex') { Clear-CodexUsageMarker -Reading $result.reading -Config $cfg }
        }
      } catch {
        $label = if ($plan -eq 'codex') { 'Codex' } else { 'Claude' }
        $result = @{ error = if ($deadline.IsCancellationRequested) { "$label usage check timed out." } else { "$label could not read usage." } }
      } finally { $deadline.Dispose() }
      $now = [datetime]::UtcNow
      $attempt = @{ at = $now.ToString('o'); error = $result.error; failures = 0; retryAt = $null }
      if ($result.error) {
        $attempt.failures = [math]::Min(4, 1 + [int]$before.failures)
        $delay = if ($result.pause) { 1440 } else { @(3, 6, 12, 30)[$attempt.failures - 1] }
        $attempt.retryAt = $now.AddMinutes($delay).ToString('o')
      }
      $state[$plan] = $attempt
      Write-CrewFileAtomic -Path $script:UsageRefreshFile -Text ($state | ConvertTo-Json)
    }
  } finally { Exit-CrewLock $lock }
}

if ($MyInvocation.InvocationName -ne '.') {
  $ErrorActionPreference = 'Stop'
  try { Invoke-CrewUsageRefresh $Minutes } catch { exit 1 }
}
