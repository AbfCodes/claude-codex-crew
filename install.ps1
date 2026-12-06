#Requires -Version 7.5
<#
.SYNOPSIS
  Installs the Claude + Codex crew for the current Windows user.

.DESCRIPTION
  - Copies the crew scripts to ~\.claude\codex-crew (keeps an existing crew.json unless -ResetConfig).
  - Adds or updates the crew rules in ~\.claude\CLAUDE.md, between codex-crew markers.
  - Sets Claude Code's status line to the crew status line, unless another one is set (-ForceStatusLine replaces it).
  - With -SetCodexModel, sets Codex's default model to the standard tier's model.
  Every file it changes is backed up first as <file>.bak-<timestamp>. Safe to run again to update.

.EXAMPLE
  pwsh -NoProfile -File .\install.ps1
  pwsh -NoProfile -File .\install.ps1 -SetCodexModel -ForceStatusLine
#>
[CmdletBinding()]
param(
  [switch]$ResetConfig,
  [switch]$ForceStatusLine,
  [switch]$SetCodexModel
)
$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot
$claudeDir = Join-Path $HOME '.claude'
$crew = Join-Path $claudeDir 'codex-crew'
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
function Write-Step([string]$Text) { Write-Host "  - $Text" }
function Backup-File([string]$Path) { if (Test-Path -LiteralPath $Path) { Copy-Item -LiteralPath $Path "$Path.bak-$stamp" } }

Write-Host 'Checking requirements'
$missing = @()
foreach ($tool in 'git', 'node', 'codex') { if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { $missing += $tool } }
if ($missing) {
  Write-Host "  Missing: $($missing -join ', ')" -ForegroundColor Yellow
  Write-Host '  Install them first: git (git-scm.com), Node.js (nodejs.org), Codex CLI (npm install -g @openai/codex).'
  exit 1
}
$login = (& codex login status 2>&1 | Out-String).Trim()
Write-Step "Codex: $login"
if ($login -notmatch '(?i)logged in') { Write-Host '  Run "codex login" and sign in with your ChatGPT account, then run this again.' -ForegroundColor Yellow; exit 1 }
if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { Write-Step 'Claude Code CLI not on PATH (fine if you only use the desktop app).' }

Write-Host "Installing crew scripts to $crew"
New-Item -ItemType Directory -Force -Path $crew | Out-Null
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $src 'crew') -File) {
  $dest = Join-Path $crew $f.Name
  if ($f.Name -eq 'crew.json' -and (Test-Path -LiteralPath $dest) -and -not $ResetConfig) { Write-Step 'kept your existing crew.json (use -ResetConfig to replace it)'; continue }
  Copy-Item -LiteralPath $f.FullName $dest -Force
  Write-Step $f.Name
}

Write-Host 'Updating CLAUDE.md'
$claudeMd = Join-Path $claudeDir 'CLAUDE.md'
$block = (Get-Content -LiteralPath (Join-Path $src 'templates\claude-md-block.md') -Raw).Replace('{{CREW}}', $crew).TrimEnd()
$start = '<!-- codex-crew:start -->'; $end = '<!-- codex-crew:end -->'
$current = if (Test-Path -LiteralPath $claudeMd) { Get-Content -LiteralPath $claudeMd -Raw } else { "# Personal instructions (all projects)`n" }
Backup-File $claudeMd
$pattern = [regex]::Escape($start) + '[\s\S]*?' + [regex]::Escape($end)
if ($current -match $pattern) { $new = [regex]::Replace($current, $pattern, { param($m) $block }); Write-Step 'replaced the existing crew section' }
else { $new = $current.TrimEnd() + "`n`n" + $block + "`n"; Write-Step 'added the crew section' }
Set-Content -LiteralPath $claudeMd -Value $new -Encoding utf8 -NoNewline

Write-Host 'Status line'
$settingsFile = Join-Path $claudeDir 'settings.json'
$settings = if (Test-Path -LiteralPath $settingsFile) { Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json -AsHashtable } else { [ordered]@{} }
$wanted = "pwsh -NoProfile -File `"$(Join-Path $crew 'crew-statusline.ps1')`""
$existing = $settings['statusLine']
if ($existing -and $existing.command -ne $wanted -and -not $ForceStatusLine) {
  Write-Step "kept your existing status line ($($existing.command)). Use -ForceStatusLine to replace it."
}
else {
  Backup-File $settingsFile
  $settings['statusLine'] = [ordered]@{ type = 'command'; command = $wanted }
  $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $settingsFile -Encoding utf8
  Write-Step 'set the crew status line (terminal sessions)'
}

if ($SetCodexModel) {
  $cfg = Get-Content -LiteralPath (Join-Path $crew 'crew.json') -Raw | ConvertFrom-Json
  $model = $cfg.tiers.standard.model
  $toml = Join-Path $HOME '.codex\config.toml'
  Backup-File $toml
  $text = if (Test-Path -LiteralPath $toml) { Get-Content -LiteralPath $toml -Raw } else { '' }
  if ($text -match '(?m)^model\s*=') { $text = [regex]::Replace($text, '(?m)^model\s*=.*$', "model = `"$model`"") }
  else { $text = "model = `"$model`"`n" + $text }
  Set-Content -LiteralPath $toml -Value $text -Encoding utf8 -NoNewline
  Write-Step "Codex default model set to $model"
}

Write-Host ''
Write-Host 'Done. Check it with:' -ForegroundColor Green
Write-Host "  pwsh -NoProfile -File `"$(Join-Path $crew 'crew-usage.ps1')`""
Write-Host "  pwsh -NoProfile -File `"$(Join-Path $crew 'codex-jobs.ps1')`" -Watch"
Write-Host 'New Claude Code sessions pick up the rules automatically.'
