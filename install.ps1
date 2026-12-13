#Requires -Version 7.5
<#
.SYNOPSIS
  Installs the Claude + Codex crew for the current user.

.DESCRIPTION
  - Copies the crew scripts to ~/.claude/codex-crew (keeps an existing crew.json unless -ResetConfig).
  - Adds or updates the crew rules in ~/.claude/CLAUDE.md, between codex-crew markers.
  - Sets Claude Code's status line to the crew status line, unless another one is set (-ForceStatusLine replaces it).
  - With -SetCodexModel, sets Codex's default model to the standard tier's model.
  - Prepares local models if Ollama is running. -PullLocalModels downloads missing base models.
  - With -Heartbeat, schedules a user heartbeat every ten minutes.
  Every file it changes is backed up first as <file>.bak-<timestamp>. Safe to run again to update.

.EXAMPLE
  pwsh -NoProfile -File ./install.ps1
  pwsh -NoProfile -File ./install.ps1 -SetCodexModel -ForceStatusLine
#>
[CmdletBinding()]
param(
  [switch]$ResetConfig,
  [switch]$ForceStatusLine,
  [switch]$SetCodexModel,
  [switch]$PullLocalModels,
  [switch]$Heartbeat
)
$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot
$claudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$crew = Join-Path $claudeDir 'codex-crew'
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
function Write-Step([string]$Text) { Write-Host "  - $Text" }
function Backup-File([string]$Path) { if (Test-Path -LiteralPath $Path) { Copy-Item -LiteralPath $Path "$Path.bak-$stamp" } }
. (Join-Path $src 'crew' 'crew-lib.ps1')

Write-Host 'Checking requirements'
$missing = @()
foreach ($tool in 'git', 'codex') { if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { $missing += $tool } }
if ($missing) {
  Write-Host "  Missing: $($missing -join ', ')" -ForegroundColor Yellow
  if ($IsWindows) { Write-Step 'Use winget install Git.Git and winget install OpenJS.NodeJS.LTS, then npm install -g @openai/codex.' }
  elseif ($IsMacOS) { Write-Step 'Use brew install git and brew install codex.' }
  elseif ($IsLinux) { Write-Step 'On Ubuntu/Debian use sudo apt install git nodejs npm, then npm install -g @openai/codex.' }
  exit 1
}
if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Step 'Node.js is only needed for the npm version of Codex.' }
$login = Invoke-CrewProbe -Name 'codex' -Arguments @('login', 'status') -TimeoutSeconds 20
if (-not $login.Ok -or $login.Output -notmatch '(?im)^logged in\b') { Write-Host -Object '  Run "codex login" and sign in with your ChatGPT account, then run this again.' -ForegroundColor Yellow; exit 1 }
Write-Step -Text 'Codex: signed in'
if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { Write-Step 'Claude Code CLI not on PATH (fine if you only use the desktop app).' }

Write-Host "Installing crew scripts to $crew"
New-Item -ItemType Directory -Force -Path $crew | Out-Null
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $src 'crew') -File) {
  $dest = Join-Path $crew $f.Name
  if ($f.Name -eq 'crew.json' -and (Test-Path -LiteralPath $dest) -and -not $ResetConfig) {
    $existingConfig = Get-Content -LiteralPath $dest -Raw | ConvertFrom-Json -AsHashtable
    $version = (Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json).version
    if ($existingConfig.version -ne $version) {
      $existingConfig['version'] = $version
      Write-CrewFileAtomic -Path $dest -Text ($existingConfig | ConvertTo-Json -Depth 100)
    }
    Write-Step -Text 'kept your existing crew settings (use -ResetConfig to replace them)'
    continue
  }
  Copy-Item -LiteralPath $f.FullName $dest -Force
  Write-Step $f.Name
}

. (Join-Path $crew 'crew-lib.ps1')
$sourceApp = Join-Path $src 'crew' 'app'
$installedApp = Join-Path $crew 'app'
if ((Test-Path -LiteralPath $sourceApp -PathType Container) -or (Test-Path -LiteralPath $installedApp -PathType Container)) {
  $null = [IO.Directory]::CreateDirectory($installedApp)
  if ((Get-Item -LiteralPath $installedApp).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The installed app folder must not be a link.' }
  $shipped = @(Get-ChildItem -LiteralPath $sourceApp -File -ErrorAction SilentlyContinue)
  foreach ($file in Get-ChildItem -LiteralPath $installedApp -File) {
    if ($file.Name -cnotin $shipped.Name) { Remove-Item -LiteralPath $file.FullName }
  }
  foreach ($file in $shipped) { Copy-Item -LiteralPath $file.FullName -Destination $installedApp -Force }
}
Install-CrewControlRoomShortcut $crew
$cfg = Read-CrewConfig
if (Get-Command ollama -CommandType Application -ErrorAction SilentlyContinue) {
  $models = Test-OllamaReady $cfg
  if ($null -ne $models) {
    Write-Host 'Preparing local models'
    foreach ($tier in $cfg.tiers.PSObject.Properties.Value | Where-Object { $_.provider -eq 'ollama' }) {
      try {
        if ($tier.baseModel -notin $models -and $PullLocalModels) {
          Write-Step "Pulling $($tier.baseModel)"
          Invoke-CrewOllama -Cfg $cfg -Arguments @('pull', $tier.baseModel) -TimeoutSeconds 600
          $models = Test-OllamaReady $cfg
        }
        if ($tier.baseModel -notin $models) { Write-Step "Run: ollama pull $($tier.baseModel)"; continue }
        Initialize-CrewLocalModel -Cfg $cfg -Tier $tier -Models $models -TimeoutSeconds 60
        Write-Step "$($tier.model) ready"
      } catch { Write-Warning $_.Exception.Message }
    }
  } else { Write-Step 'Ollama is not running; skipping local model setup.' }
}

Write-Host 'Updating CLAUDE.md'
$claudeMd = Join-Path $claudeDir 'CLAUDE.md'
$crewPath = $crew.Replace([IO.Path]::DirectorySeparatorChar, '/')
$template = Join-Path $crew 'claude-md-block.md'
Copy-Item -LiteralPath (Join-Path $src 'templates' 'claude-md-block.md') -Destination $template -Force
$block = (Get-Content -LiteralPath $template -Raw).Replace('{{CREW}}', $crewPath).TrimEnd()
Backup-File $claudeMd
Set-CrewRulesBlock -Path $claudeMd -Block $block

Write-Host 'Status line'
$settingsFile = Join-Path $claudeDir 'settings.json'
$settings = if (Test-Path -LiteralPath $settingsFile) { Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json -AsHashtable } else { [ordered]@{} }
# Prefer the plain command name: install folders such as WindowsApps or snap revisions
# change when PowerShell updates, which would silently break a hard-coded path.
$pwsh = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { (Get-PwshPath).Replace([IO.Path]::DirectorySeparatorChar, '/') }
$statusScript = (Join-Path $crew 'crew-statusline.ps1').Replace([IO.Path]::DirectorySeparatorChar, '/')
if ($pwsh -eq 'pwsh') { $wanted = "pwsh -NoProfile -File `"$statusScript`"" }
elseif ($IsWindows) { $wanted = "`"$pwsh`" -NoProfile -File `"$statusScript`"" }
else {
  $quotedApostrophe = "'`"'`"'"
  $wanted = "'$($pwsh.Replace("'", $quotedApostrophe))' -NoProfile -File '$($statusScript.Replace("'", $quotedApostrophe))'"
}
$existing = $settings['statusLine']
$previousCommand = "pwsh -NoProfile -File `"$(Join-Path $crew 'crew-statusline.ps1')`""
if ($existing -and $existing.command -notin $wanted, $previousCommand -and -not $ForceStatusLine) {
  Write-Step "kept your existing status line ($($existing.command)). Use -ForceStatusLine to replace it."
}
else {
  Backup-File $settingsFile
  $settings['statusLine'] = [ordered]@{ type = 'command'; command = $wanted }
  $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $settingsFile -Encoding utf8NoBOM
  Write-Step 'set the crew status line (terminal sessions)'
}

if ($SetCodexModel) {
  $model = $cfg.tiers.standard.model
  $toml = Join-Path $codexHome 'config.toml'
  $null = [IO.Directory]::CreateDirectory($codexHome)
  Backup-File $toml
  $text = if (Test-Path -LiteralPath $toml) { Get-Content -LiteralPath $toml -Raw } else { '' }
  if ($text -match '(?m)^model\s*=') { $text = [regex]::Replace($text, '(?m)^model\s*=.*$', "model = `"$model`"") }
  else { $text = "model = `"$model`"`n" + $text }
  Set-Content -LiteralPath $toml -Value $text -Encoding utf8NoBOM -NoNewline
  Write-Step "Codex default model set to $model"
}

Write-Host ''
if ($Heartbeat) {
  Register-CrewHeartbeat
  Write-Step 'scheduled the crew heartbeat every ten minutes'
}
if ($IsWindows) {
  $shimDir = Join-Path $env:LOCALAPPDATA 'Microsoft' 'WindowsApps'
  $shim = Join-Path $shimDir 'crew.cmd'
  $shimText = Get-CrewShimText -CrewPath $crew
  if ((Test-Path -LiteralPath $shim) -and [IO.File]::ReadAllText($shim) -cne $shimText) {
    Write-Warning -Message "Kept an existing command at $shim. Move it aside and reinstall to enable this crew command."
  } else {
    $null = [IO.Directory]::CreateDirectory($shimDir)
    [IO.File]::WriteAllText($shim, $shimText)
  }
} else {
  $entry = if (-not $env:CLAUDE_CONFIG_DIR) { '~/.claude/codex-crew/crew.ps1' }
  else {
    $quote = "'`"'`"'"
    ("'" + (Join-Path $crew 'crew.ps1').Replace("'", $quote) + "'").Replace("'", $quote)
  }
  Write-Host -Object "Add to your shell profile: alias crew='pwsh -NoProfile -File $entry'"
}
Write-Host 'Done. Check it with:' -ForegroundColor Green
Write-Host -Object '  crew app'
Write-Host -Object '  crew status'
Write-Host -Object '  crew jobs -Watch'
Write-Host 'New Claude Code sessions pick up the rules automatically.'
& (Join-Path $crew 'crew-doctor.ps1')
exit 0
