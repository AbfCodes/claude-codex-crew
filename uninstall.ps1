#Requires -Version 7.5
<#
.SYNOPSIS
  Removes the crew rules from ~/.claude/CLAUDE.md and the crew status line from settings.json.
  Removes the heartbeat schedule if installed.
  With -RemoveFiles it also deletes ~/.claude/codex-crew (job history included).
  Changed files are backed up first as <file>.bak-<timestamp>.
#>
[CmdletBinding()]
param([switch]$RemoveFiles)
$ErrorActionPreference = 'Stop'
$claudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$crew = Join-Path $claudeDir 'codex-crew'
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')

. (Join-Path $PSScriptRoot 'crew' 'crew-lib.ps1')
$receiptPath = Join-Path $crew 'locks' 'control-room.json'
if (Test-Path -LiteralPath $receiptPath -PathType Leaf) {
  $script:CrewDir = $crew
  $roomLock = Enter-CrewLock -Name 'control-room' -TimeoutMs 16000
  try {
    $owned = Get-CrewOwnedControlRoom (Get-CrewControlRoomReceipt $receiptPath) (Join-Path $crew 'crew-dashboard.ps1')
    if ($owned) { Stop-CrewControlRoom $owned $receiptPath }
  } finally { Exit-CrewLock $roomLock }
}
if ($IsWindows) {
  Uninstall-CrewControlRoomShortcut $crew
}
if ($IsWindows -and $env:LOCALAPPDATA) {
  $shim = Join-Path $env:LOCALAPPDATA 'Microsoft' 'WindowsApps' 'crew.cmd'
  if ((Test-Path -LiteralPath $shim -PathType Leaf) -and [IO.File]::ReadAllText($shim) -ceq (Get-CrewShimText -CrewPath $crew)) {
    Remove-Item -LiteralPath $shim
    Write-Host -Object 'Removed the crew command'
  }
}

$heartbeatReceipt = Join-Path $crew 'heartbeat.installed'
if (Test-Path -LiteralPath $heartbeatReceipt) {
  . (Join-Path $PSScriptRoot 'crew' 'crew-heartbeat-schedule.ps1')
  Set-CrewHeartbeatSchedule -Remove
  Remove-Item -LiteralPath $heartbeatReceipt
}

$claudeMd = Join-Path $claudeDir 'CLAUDE.md'
if (Test-Path -LiteralPath $claudeMd) {
  $text = Get-Content -LiteralPath $claudeMd -Raw
  $pattern = '\s*' + [regex]::Escape('<!-- codex-crew:start -->') + '[\s\S]*?' + [regex]::Escape('<!-- codex-crew:end -->')
  if ($text -match $pattern) {
    Copy-Item -LiteralPath $claudeMd "$claudeMd.bak-$stamp"
    Set-Content -LiteralPath $claudeMd -Value ([regex]::Replace($text, $pattern, '').TrimEnd() + "`n") -Encoding utf8NoBOM -NoNewline
    Write-Host 'Removed the crew section from CLAUDE.md'
  }
}
$settingsFile = Join-Path $claudeDir 'settings.json'
if (Test-Path -LiteralPath $settingsFile) {
  $settings = Get-Content -LiteralPath $settingsFile -Raw | ConvertFrom-Json -AsHashtable
  if ($settings['statusLine'] -and "$($settings['statusLine'].command)" -like '*crew-statusline.ps1*') {
    Copy-Item -LiteralPath $settingsFile "$settingsFile.bak-$stamp"
    $settings.Remove('statusLine')
    $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $settingsFile -Encoding utf8NoBOM
    Write-Host 'Removed the crew status line'
  }
}
if ($RemoveFiles -and (Test-Path -LiteralPath $crew)) {
  $target = Get-Item -LiteralPath $crew -Force
  if (-not $target.PSIsContainer -or $target.FullName -ne [IO.Path]::GetFullPath($crew) -or ($target.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw "Refusing to remove an unexpected crew directory: $crew"
  }
  Remove-Item -LiteralPath $target.FullName -Recurse -Force
  Write-Host "Deleted $crew"
}
Write-Host 'Uninstalled. Codex CLI and its settings are untouched.'
