[CmdletBinding()]
param([switch]$Fix)

$ErrorActionPreference = 'Stop'
function New-DoctorRow([string]$Check, [string]$Status, [string]$Detail, [string]$Command = '') {
  [pscustomobject]@{ Check = $Check; Status = $Status; Detail = $Detail; 'Fix command' = $Command }
}

$pwshInstall = if ($IsMacOS) { 'brew install powershell' } elseif ($IsLinux) { 'sudo apt-get install powershell' }
else { 'winget install --id Microsoft.PowerShell -e' }
if ($PSVersionTable.PSVersion -lt [version]'7.5') {
  New-DoctorRow -Check 'PowerShell' -Status 'action needed' -Detail 'PowerShell 7.5 or newer is required; other checks skipped.' -Command $pwshInstall | Format-Table -Wrap
  exit 1
}

$lib = Join-Path $PSScriptRoot 'crew-lib.ps1'
. $lib
. (Join-Path $PSScriptRoot 'crew-heartbeat-schedule.ps1')
$claudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$heartbeatCommand = 'pwsh -NoProfile -File ./install.ps1 -Heartbeat'
$heartbeatScript = Join-Path $PSScriptRoot 'crew-heartbeat.ps1'

function Get-DoctorHeartbeat {
  if ($IsWindows) {
    $schedule = Get-CrewHeartbeatSchedule -Platform 'Windows'
    $query = Invoke-CrewProbe -Name 'schtasks.exe' -Arguments ($schedule.query + '/XML')
    if ($query.Output -match '(?i)access is denied|0x80070005') { return 'schtasks denied access; run install.ps1 -Heartbeat yourself, see issue #37' }
    if (-not $query.Ok) { return "Could not read heartbeat registration ($($query.Detail))." }
    try {
      $action = ([xml]$query.Output.Trim()).Task.Actions.Exec
      if ($action.Command -match '(?i)(^|[\/])conhost\.exe$' -and $action.Arguments -match '^--headless\s' -and
        $action.Arguments.Contains($heartbeatScript, [StringComparison]::OrdinalIgnoreCase)) { return }
    } catch { }
    return 'Heartbeat must run this installation through conhost.exe --headless.'
  }
  if ($IsMacOS) {
    $user = Invoke-CrewProbe -Name 'id' -Arguments @('-u')
    if (-not $user.Ok) { return "Could not determine user ID ($($user.Detail))." }
    $schedule = Get-CrewHeartbeatSchedule -Platform 'macOS' -HomeDir $HOME -UserId $user.Output.Trim()
    $query = Invoke-CrewProbe -Name 'launchctl' -Arguments $schedule.query
    if ($query.Ok -and $query.Output.Contains($heartbeatScript)) { return }
  } elseif ($IsLinux) {
    $schedule = Get-CrewHeartbeatSchedule -Platform 'Linux' -Pwsh (Get-PwshPath) -ScriptPath $heartbeatScript
    $query = Invoke-CrewProbe -Name 'crontab' -Arguments @('-l')
    if ($query.Ok -and $schedule.line -cin ($query.Output -split '\r?\n')) { return }
  } else { return 'No heartbeat scheduler for this platform.' }
  return "Heartbeat not registered for this installation ($($query.Detail))."
}

$checks = @(
  New-DoctorRow -Check 'PowerShell' -Status 'OK' -Detail "$($PSVersionTable.PSVersion)"
  $git = Invoke-CrewProbe -Name 'git' -Arguments @('--version')
  if ($git.Ok) { New-DoctorRow -Check 'Git' -Status 'OK' -Detail 'Available' }
  else {
    $gitInstall = if ($IsWindows) { 'winget install --id Git.Git -e' } elseif ($IsMacOS) { 'brew install git' } else { 'sudo apt-get install git' }
    New-DoctorRow -Check 'Git' -Status 'action needed' -Detail $git.Detail -Command $gitInstall
  }

  $codex = Invoke-CrewProbe -Name 'codex' -Arguments @('login', 'status')
  if ($codex.Ok -and $codex.Output -match '(?im)^logged in\b') { New-DoctorRow -Check 'Codex' -Status 'OK' -Detail 'Signed in' }
  elseif ($codex.Detail -eq 'not on PATH') {
    New-DoctorRow -Check 'Codex' -Status 'action needed' -Detail 'Not on PATH; install, then sign in.' -Command 'npm install -g @openai/codex; codex login'
  } else { New-DoctorRow -Check 'Codex' -Status 'action needed' -Detail "Sign-in not confirmed ($($codex.Detail))." -Command 'codex login' }

  $cfg = $null; $models = $null
  try { $cfg = Read-CrewConfig } catch { }
  if ($cfg) { $models = Test-OllamaReady -Cfg $cfg }
  $ollama = Get-Command -Name ollama -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  $ollamaCommand = if ($ollama) { 'ollama serve' } elseif ($IsWindows) { 'winget install --id Ollama.Ollama -e' }
  elseif ($IsMacOS) { 'brew install ollama; ollama serve' } else { 'curl -fsSL https://ollama.com/install.sh | sh' }
  if ($null -ne $models) { New-DoctorRow -Check 'Ollama' -Status 'OK' -Detail 'API reachable' }
  else { New-DoctorRow -Check 'Ollama' -Status 'action needed' -Detail 'API unavailable; local jobs are optional.' -Command $ollamaCommand }
  foreach ($tierName in 'local', 'local-plus') {
    $tier = $cfg.tiers.$tierName
    $label = "Model ($tierName)"
    if (-not $tier.model -or -not $tier.baseModel) {
      New-DoctorRow -Check $label -Status 'action needed' -Detail 'Missing tier configuration; back up your config before resetting it.' -Command 'pwsh -NoProfile -File ./install.ps1 -ResetConfig'
    } elseif ($null -eq $models) { New-DoctorRow -Check $label -Status 'action needed' -Detail 'Skipped: Ollama is unavailable.' -Command $ollamaCommand }
    elseif ($tier.model -in $models) { New-DoctorRow -Check $label -Status 'OK' -Detail $tier.model }
    elseif ($Fix -and $ollama) {
      try {
        if ($tier.baseModel -notin $models) {
          Invoke-CrewOllama -Cfg $cfg -Arguments @('pull', $tier.baseModel) -TimeoutSeconds 600
          $models = Test-OllamaReady -Cfg $cfg
        }
        Initialize-CrewLocalModel -Cfg $cfg -Tier $tier -Models $models -TimeoutSeconds 60
        $models = Test-OllamaReady -Cfg $cfg
        if ($tier.model -notin $models) { throw 'Model not listed after creation.' }
        New-DoctorRow -Check $label -Status 'fixed' -Detail $tier.model
      } catch { New-DoctorRow -Check $label -Status 'action needed' -Detail "Could not prepare $($tier.model)." -Command 'crew doctor -Fix' }
    } else {
      $modelCommand = if ($ollama) { 'crew doctor -Fix' } else { $ollamaCommand }
      New-DoctorRow -Check $label -Status 'action needed' -Detail "$($tier.model) missing." -Command $modelCommand
    }
  }

  $heartbeat = Get-DoctorHeartbeat
  if (-not $heartbeat) { New-DoctorRow -Check 'Heartbeat' -Status 'OK' -Detail 'Registered' }
  else {
    if ($Fix -and $heartbeat -notmatch 'not on PATH|timed out|denied access|^No heartbeat scheduler') {
      $repair = Invoke-CrewProbe -Name (Get-PwshPath) -TimeoutSeconds 20 -Arguments @('-NoProfile', '-NonInteractive', '-CommandWithArgs',
        '$ErrorActionPreference = "Stop"; . $args[0]; Register-CrewHeartbeat', $lib)
      if ($repair.Ok) { $heartbeat = Get-DoctorHeartbeat }
      elseif ($IsWindows -and $repair.Output -match '(?i)access is denied|0x80070005') {
        $heartbeat = 'schtasks denied access; run install.ps1 -Heartbeat yourself, see issue #37'
      } else { $heartbeat = "Registration failed ($($repair.Detail))." }
    }
    if ($heartbeat) { New-DoctorRow -Check 'Heartbeat' -Status 'action needed' -Detail $heartbeat -Command $heartbeatCommand }
    else { New-DoctorRow -Check 'Heartbeat' -Status 'fixed' -Detail 'Registered' }
  }

  $statusLine = $null
  try { $statusLine = (Get-Content -LiteralPath (Join-Path $claudeDir 'settings.json') -Raw | ConvertFrom-Json).statusLine } catch { }
  $statusPath = (Join-Path $PSScriptRoot 'crew-statusline.ps1').Replace('\', '/')
  $statusPattern = '\s-File\s+[''"]?' + [regex]::Escape($statusPath) + '[''"]?\s*$'
  if ($statusLine.type -eq 'command' -and "$($statusLine.command)".Replace('\', '/') -match $statusPattern) {
    New-DoctorRow -Check 'Claude status line' -Status 'OK' -Detail 'Crew status line set'
  } else {
    New-DoctorRow -Check 'Claude status line' -Status 'action needed' -Detail 'Missing or different status line.' -Command 'pwsh -NoProfile -File ./install.ps1 -ForceStatusLine'
  }

  $claudeMd = Join-Path $claudeDir 'CLAUDE.md'
  try {
    $template = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'claude-md-block.md') -Raw).Replace('{{CREW}}', $PSScriptRoot.Replace('\', '/')).TrimEnd()
    $current = [string]$(if (Test-Path -LiteralPath $claudeMd) { Get-Content -LiteralPath $claudeMd -Raw })
    $blocks = [regex]::Matches($current, (Get-CrewRulesPattern))
    $cleanMarkers = $blocks.Count -le 1 -and ([regex]::Matches($current, '<!-- codex-crew:(start|end) -->').Count -eq 2 * $blocks.Count)
    if ($cleanMarkers -and $blocks.Count -eq 1 -and ($blocks[0].Value -replace '\r\n', "`n") -ceq ($template -replace '\r\n', "`n")) {
      New-DoctorRow -Check 'CLAUDE.md block' -Status 'OK' -Detail 'Matches installed template'
    } elseif ($Fix -and $cleanMarkers -and $template -match (Get-CrewRulesPattern)) {
      if (Test-Path -LiteralPath $claudeMd) { Copy-Item -LiteralPath $claudeMd -Destination "$claudeMd.bak-$((Get-Date).ToString('yyyyMMdd-HHmmss'))" }
      Set-CrewRulesBlock -Path $claudeMd -Block $template
      New-DoctorRow -Check 'CLAUDE.md block' -Status 'fixed' -Detail 'Updated crew rules'
    } elseif ($cleanMarkers) {
      New-DoctorRow -Check 'CLAUDE.md block' -Status 'action needed' -Detail 'Rules missing or differ from the installed template.' -Command 'crew doctor -Fix'
    } else {
      New-DoctorRow -Check 'CLAUDE.md block' -Status 'action needed' -Detail 'Resolve duplicate or incomplete markers manually.' -Command $(if ($IsWindows) { "notepad.exe `"$claudeMd`"" } else { "vi `"$claudeMd`"" })
    }
  } catch {
    New-DoctorRow -Check 'CLAUDE.md block' -Status 'action needed' -Detail 'Could not compare or repair rules; check file access and reinstall if the template is missing.' -Command 'pwsh -NoProfile -File ./install.ps1'
  }

  $claude = Invoke-CrewProbe -Name 'claude' -Arguments @('auth', 'status')
  if ($claude.Ok) { New-DoctorRow -Check 'Claude CLI' -Status 'OK' -Detail 'Signed in' }
  else {
    $claudeCommand = if ($claude.Detail -eq 'not on PATH') { 'npm install -g @anthropic-ai/claude-code; claude auth login' } else { 'claude auth login' }
    $claudeOutput = $claude.Output.Trim() -replace '\s+', ' '
    New-DoctorRow -Check 'Claude CLI' -Status 'action needed' -Detail "Terminal sign-in not confirmed ($($claude.Detail)) $claudeOutput; desktop sessions do not need it." -Command $claudeCommand
  }

  if (Test-CrewDispatcherRunning -ReadOnly) { New-DoctorRow -Check 'Dispatcher' -Status 'OK' -Detail 'Running' }
  elseif (Read-CrewJobs | Where-Object { $_.status -eq 'queued' } | Select-Object -First 1) {
    New-DoctorRow -Check 'Dispatcher' -Status 'action needed' -Detail 'Stopped with jobs queued.' -Command 'crew status'
  } else { New-DoctorRow -Check 'Dispatcher' -Status 'OK' -Detail 'Idle; no queued jobs' }

  try {
    $stale = @(Get-CrewStaleLock)
    $removed = @()
    if ($stale.Count -and $Fix) { $removed = @(Remove-CrewStaleLock); $stale = @(Get-CrewStaleLock) }
    if ($stale.Count) { New-DoctorRow -Check 'Locks' -Status 'action needed' -Detail ($stale -join ', ') -Command 'crew doctor -Fix' }
    elseif ($removed) { New-DoctorRow -Check 'Locks' -Status 'fixed' -Detail ($removed -join ', ') }
    else { New-DoctorRow -Check 'Locks' -Status 'OK' -Detail 'No stale locks' }
  } catch { New-DoctorRow -Check 'Locks' -Status 'action needed' -Detail 'Could not inspect or remove locks.' -Command 'crew doctor -Fix' }

  try {
    $drive = [IO.DriveInfo]::GetDrives() | Where-Object { $PSScriptRoot.StartsWith($_.Name, [StringComparison]::OrdinalIgnoreCase) -and
      ($_.Name.EndsWith([IO.Path]::DirectorySeparatorChar) -or $PSScriptRoot -eq $_.Name -or $PSScriptRoot[$_.Name.Length] -eq [IO.Path]::DirectorySeparatorChar) } |
      Sort-Object -Property { $_.Name.Length } -Descending | Select-Object -First 1
    if (-not $drive) { $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($PSScriptRoot)) }
    $free = $drive.AvailableFreeSpace
    $detail = '{0:F2} GB available on {1}' -f ($free / 1GB), $drive.Name
    if ($free -ge 2GB) { New-DoctorRow -Check 'Disk space' -Status 'OK' -Detail $detail }
    else { New-DoctorRow -Check 'Disk space' -Status 'action needed' -Detail "$detail; free space on this drive. Preview old jobs with crew prune -DryRun before deleting them." -Command 'crew prune' }
  } catch { New-DoctorRow -Check 'Disk space' -Status 'action needed' -Detail 'Could not read free disk space.' -Command 'Get-PSDrive -PSProvider FileSystem' }
)

$checks | Format-Table -AutoSize -Wrap | Out-String -Width 140 | Write-Output
if ($checks.Status -contains 'action needed') { exit 1 }
exit 0
