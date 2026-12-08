[CmdletBinding()]
param([switch]$Fix)

$ErrorActionPreference = 'Stop'
function New-DoctorRow([string]$Check, [string]$Status, [string]$Detail, [string]$Command = '') {
  [pscustomobject]@{ Check = $Check; Status = $Status; Detail = $Detail; 'Fix command' = $Command }
}

$pwshInstall = if ($IsMacOS) { 'brew install powershell' } elseif ($IsLinux) { 'sudo apt-get install powershell' }
else { 'winget install --id Microsoft.PowerShell -e' }
if ($PSVersionTable.PSVersion -lt [version]'7.5') {
  New-DoctorRow 'PowerShell' 'action needed' 'PowerShell 7.5 or newer is required; other checks skipped.' $pwshInstall | Format-Table -Wrap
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
  New-DoctorRow 'PowerShell' 'OK' "$($PSVersionTable.PSVersion)"
  $git = Invoke-CrewProbe -Name 'git' -Arguments @('--version')
  if ($git.Ok) { New-DoctorRow 'Git' 'OK' 'Available' }
  else {
    $gitInstall = if ($IsWindows) { 'winget install --id Git.Git -e' } elseif ($IsMacOS) { 'brew install git' } else { 'sudo apt-get install git' }
    New-DoctorRow 'Git' 'action needed' $git.Detail $gitInstall
  }

  $codex = Invoke-CrewProbe -Name 'codex' -Arguments @('login', 'status')
  if ($codex.Ok -and $codex.Output -match '(?im)^logged in\b') { New-DoctorRow 'Codex' 'OK' 'Signed in' }
  elseif ($codex.Detail -eq 'not on PATH') {
    New-DoctorRow 'Codex' 'action needed' 'Not on PATH; install, then sign in.' 'npm install -g @openai/codex; codex login'
  } else { New-DoctorRow 'Codex' 'action needed' "Sign-in not confirmed ($($codex.Detail))." 'codex login' }

  $cfg = $null; $models = $null
  try { $cfg = Read-CrewConfig } catch { }
  if ($cfg) { $models = Test-OllamaReady $cfg }
  $ollama = Get-Command ollama -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  $ollamaCommand = if ($ollama) { 'ollama serve' } elseif ($IsWindows) { 'winget install --id Ollama.Ollama -e' }
  elseif ($IsMacOS) { 'brew install ollama; ollama serve' } else { 'curl -fsSL https://ollama.com/install.sh | sh' }
  if ($null -ne $models) { New-DoctorRow 'Ollama' 'OK' 'API reachable' }
  else { New-DoctorRow 'Ollama' 'action needed' 'API unavailable; local jobs are optional.' $ollamaCommand }
  foreach ($tierName in 'local', 'local-plus') {
    $tier = $cfg.tiers.$tierName
    $label = "Model ($tierName)"
    if (-not $tier.model -or -not $tier.baseModel) {
      New-DoctorRow $label 'action needed' 'Missing tier configuration; back up your config before resetting it.' 'pwsh -NoProfile -File ./install.ps1 -ResetConfig'
    } elseif ($null -eq $models) { New-DoctorRow $label 'action needed' 'Skipped: Ollama is unavailable.' $ollamaCommand }
    elseif ($tier.model -in $models) { New-DoctorRow $label 'OK' $tier.model }
    elseif ($Fix -and $ollama) {
      try {
        if ($tier.baseModel -notin $models) {
          Invoke-CrewOllama $cfg @('pull', $tier.baseModel) -TimeoutSeconds 600
          $models = Test-OllamaReady $cfg
        }
        Initialize-CrewLocalModel $cfg $tier $models -TimeoutSeconds 60
        $models = Test-OllamaReady $cfg
        if ($tier.model -notin $models) { throw 'Model not listed after creation.' }
        New-DoctorRow $label 'fixed' $tier.model
      } catch { New-DoctorRow $label 'action needed' "Could not prepare $($tier.model)." 'crew doctor -Fix' }
    } else {
      $modelCommand = if ($ollama) { 'crew doctor -Fix' } else { $ollamaCommand }
      New-DoctorRow $label 'action needed' "$($tier.model) missing." $modelCommand
    }
  }

  $heartbeat = Get-DoctorHeartbeat
  if (-not $heartbeat) { New-DoctorRow 'Heartbeat' 'OK' 'Registered' }
  else {
    if ($Fix -and $heartbeat -notmatch 'not on PATH|timed out|denied access|^No heartbeat scheduler') {
      $repair = Invoke-CrewProbe -Name (Get-PwshPath) -TimeoutSeconds 20 -Arguments @('-NoProfile', '-NonInteractive', '-CommandWithArgs',
        '$ErrorActionPreference = "Stop"; . $args[0]; Register-CrewHeartbeat', $lib)
      if ($repair.Ok) { $heartbeat = Get-DoctorHeartbeat }
      elseif ($IsWindows -and $repair.Output -match '(?i)access is denied|0x80070005') {
        $heartbeat = 'schtasks denied access; run install.ps1 -Heartbeat yourself, see issue #37'
      } else { $heartbeat = "Registration failed ($($repair.Detail))." }
    }
    if ($heartbeat) { New-DoctorRow 'Heartbeat' 'action needed' $heartbeat $heartbeatCommand }
    else { New-DoctorRow 'Heartbeat' 'fixed' 'Registered' }
  }

  $statusLine = $null
  try { $statusLine = (Get-Content -LiteralPath (Join-Path $claudeDir 'settings.json') -Raw | ConvertFrom-Json).statusLine } catch { }
  $statusPath = (Join-Path $PSScriptRoot 'crew-statusline.ps1').Replace('\', '/')
  $statusPattern = '\s-File\s+[''"]?' + [regex]::Escape($statusPath) + '[''"]?\s*$'
  if ($statusLine.type -eq 'command' -and "$($statusLine.command)".Replace('\', '/') -match $statusPattern) {
    New-DoctorRow 'Claude status line' 'OK' 'Crew status line set'
  } else {
    New-DoctorRow 'Claude status line' 'action needed' 'Missing or different status line.' 'pwsh -NoProfile -File ./install.ps1 -ForceStatusLine'
  }

  $claudeMd = Join-Path $claudeDir 'CLAUDE.md'
  try {
    $template = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'claude-md-block.md') -Raw).Replace('{{CREW}}', $PSScriptRoot.Replace('\', '/')).TrimEnd()
    $current = [string]$(if (Test-Path -LiteralPath $claudeMd) { Get-Content -LiteralPath $claudeMd -Raw })
    $blocks = [regex]::Matches($current, (Get-CrewRulesPattern))
    $cleanMarkers = $blocks.Count -le 1 -and ([regex]::Matches($current, '<!-- codex-crew:(start|end) -->').Count -eq 2 * $blocks.Count)
    if ($cleanMarkers -and $blocks.Count -eq 1 -and ($blocks[0].Value -replace '\r\n', "`n") -ceq ($template -replace '\r\n', "`n")) {
      New-DoctorRow 'CLAUDE.md block' 'OK' 'Matches installed template'
    } elseif ($Fix -and $cleanMarkers -and $template -match (Get-CrewRulesPattern)) {
      if (Test-Path -LiteralPath $claudeMd) { Copy-Item -LiteralPath $claudeMd -Destination "$claudeMd.bak-$((Get-Date).ToString('yyyyMMdd-HHmmss'))" }
      Set-CrewRulesBlock -Path $claudeMd -Block $template
      New-DoctorRow 'CLAUDE.md block' 'fixed' 'Updated crew rules'
    } elseif ($cleanMarkers) {
      New-DoctorRow 'CLAUDE.md block' 'action needed' 'Rules missing or differ from the installed template.' 'crew doctor -Fix'
    } else {
      New-DoctorRow 'CLAUDE.md block' 'action needed' 'Resolve duplicate or incomplete markers manually.' $(if ($IsWindows) { "notepad.exe `"$claudeMd`"" } else { "vi `"$claudeMd`"" })
    }
  } catch {
    New-DoctorRow 'CLAUDE.md block' 'action needed' 'Could not compare or repair rules; check file access and reinstall if the template is missing.' 'pwsh -NoProfile -File ./install.ps1'
  }

  $claude = Invoke-CrewProbe -Name 'claude' -Arguments @('auth', 'status')
  if ($claude.Ok) { New-DoctorRow 'Claude CLI' 'OK' 'Signed in' }
  else {
    $claudeCommand = if ($claude.Detail -eq 'not on PATH') { 'npm install -g @anthropic-ai/claude-code; claude auth login' } else { 'claude auth login' }
    New-DoctorRow 'Claude CLI' 'action needed' "Terminal sign-in not confirmed ($($claude.Detail)); desktop sessions do not need it." $claudeCommand
  }

  if (Test-CrewDispatcherRunning -ReadOnly) { New-DoctorRow 'Dispatcher' 'OK' 'Running' }
  elseif (Read-CrewJobs | Where-Object { $_.status -eq 'queued' } | Select-Object -First 1) {
    New-DoctorRow 'Dispatcher' 'action needed' 'Stopped with jobs queued.' 'crew status'
  } else { New-DoctorRow 'Dispatcher' 'OK' 'Idle; no queued jobs' }

  try {
    $stale = @(Get-CrewStaleLock)
    $removed = @()
    if ($stale.Count -and $Fix) { $removed = @(Remove-CrewStaleLock); $stale = @(Get-CrewStaleLock) }
    if ($stale.Count) { New-DoctorRow 'Locks' 'action needed' ($stale -join ', ') 'crew doctor -Fix' }
    elseif ($removed) { New-DoctorRow 'Locks' 'fixed' ($removed -join ', ') }
    else { New-DoctorRow 'Locks' 'OK' 'No stale locks' }
  } catch { New-DoctorRow 'Locks' 'action needed' 'Could not inspect or remove locks.' 'crew doctor -Fix' }

  try {
    $drive = [IO.DriveInfo]::GetDrives() | Where-Object { $PSScriptRoot.StartsWith($_.Name, [StringComparison]::OrdinalIgnoreCase) -and
      ($_.Name.EndsWith([IO.Path]::DirectorySeparatorChar) -or $PSScriptRoot -eq $_.Name -or $PSScriptRoot[$_.Name.Length] -eq [IO.Path]::DirectorySeparatorChar) } |
      Sort-Object { $_.Name.Length } -Descending | Select-Object -First 1
    if (-not $drive) { $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($PSScriptRoot)) }
    $free = $drive.AvailableFreeSpace
    $detail = '{0:F2} GB available on {1}' -f ($free / 1GB), $drive.Name
    if ($free -ge 2GB) { New-DoctorRow 'Disk space' 'OK' $detail }
    else { New-DoctorRow 'Disk space' 'action needed' "$detail; free space on this drive. Preview old jobs with crew prune -DryRun before deleting them." 'crew prune' }
  } catch { New-DoctorRow 'Disk space' 'action needed' 'Could not read free disk space.' 'Get-PSDrive -PSProvider FileSystem' }
)

$checks | Format-Table -AutoSize -Wrap | Out-String -Width 140 | Write-Output
if ($checks.Status -contains 'action needed') { exit 1 }
exit 0
