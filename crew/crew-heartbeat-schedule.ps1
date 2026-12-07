function Get-CrewHeartbeatSchedule([string]$Platform, [string]$Pwsh, [string]$ScriptPath, [string]$HomeDir, [string]$UserId) {
  $task = 'codex-crew-heartbeat'
  switch ($Platform) {
    'Windows' {
      # conhost --headless runs the console app without ever showing a window;
      # -WindowStyle Hidden alone still flashes one every run.
      return @{
        query = @('/Query', '/TN', $task)
        register = @('/Create', '/SC', 'MINUTE', '/MO', '10', '/TN', $task, '/TR', "conhost.exe --headless `"$Pwsh`" -NoProfile -WindowStyle Hidden -File `"$ScriptPath`"", '/F')
        remove = @('/Delete', '/TN', $task, '/F')
      }
    }
    'macOS' {
      $label = 'com.codex-crew.heartbeat'
      $path = [IO.Path]::Combine($HomeDir, 'Library', 'LaunchAgents', "$label.plist")
      $arguments = foreach ($item in $Pwsh, '-NoProfile', '-File', $ScriptPath) {
        '<string>' + [Security.SecurityElement]::Escape($item) + '</string>'
      }
      return @{
        path = $path
        query = @('print', "gui/$UserId/$label")
        register = @('bootstrap', "gui/$UserId", $path)
        remove = @('bootout', "gui/$UserId/$label")
        plist = '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Label</key><string>' + $label + '</string><key>ProgramArguments</key><array>' + ($arguments -join '') + '</array><key>StartInterval</key><integer>600</integer></dict></plist>'
      }
    }
    'Linux' {
      $escape = "'`"'`"'"
      $command = "'$($Pwsh.Replace("'", $escape))' -NoProfile -File '$($ScriptPath.Replace("'", $escape))'".Replace('%', '\%')
      return @{ line = "*/10 * * * * $command # $task"; tag = "# $task" }
    }
  }
}

function Set-CrewHeartbeatSchedule([string]$Pwsh, [string]$ScriptPath, [switch]$Remove) {
  if ($IsWindows) {
    $schedule = Get-CrewHeartbeatSchedule -Platform 'Windows' -Pwsh $Pwsh -ScriptPath $ScriptPath
    if ($Remove) {
      $query = $schedule.query
      $null = & schtasks.exe @query 2>&1
      if ($LASTEXITCODE -ne 0) { return }
    }
    $arguments = if ($Remove) { $schedule.remove } else { $schedule.register }
    $null = & schtasks.exe @arguments
    if ($LASTEXITCODE -ne 0) { throw 'Could not update the heartbeat task in Task Scheduler.' }
  }
  elseif ($IsMacOS) {
    $uid = (& id -u)
    if ($LASTEXITCODE -ne 0) { throw 'Could not determine the user ID for launchd.' }
    $schedule = Get-CrewHeartbeatSchedule -Platform 'macOS' -Pwsh $Pwsh -ScriptPath $ScriptPath -HomeDir $HOME -UserId $uid
    $query = $schedule.query
    $null = & launchctl @query 2>&1
    if ($LASTEXITCODE -eq 0) {
      $arguments = $schedule.remove
      & launchctl @arguments
      if ($LASTEXITCODE -ne 0) { throw 'Could not unload the heartbeat LaunchAgent.' }
    }
    if ($Remove) {
      [IO.File]::Delete($schedule.path)
      return
    }
    $null = [IO.Directory]::CreateDirectory((Split-Path $schedule.path))
    Set-Content -LiteralPath $schedule.path -Value $schedule.plist -Encoding utf8
    $arguments = $schedule.register
    & launchctl @arguments
    if ($LASTEXITCODE -ne 0) { throw 'Could not load the heartbeat LaunchAgent.' }
  }
  elseif ($IsLinux) {
    if (-not (Get-Command crontab -CommandType Application -ErrorAction SilentlyContinue)) {
      if ($Remove) { return }
      throw 'crontab is required to install the heartbeat on Linux.'
    }
    $schedule = Get-CrewHeartbeatSchedule -Platform 'Linux' -Pwsh $Pwsh -ScriptPath $ScriptPath
    $lines = @(& env LC_ALL=C crontab -l 2>&1)
    if ($LASTEXITCODE -ne 0) {
      if ($LASTEXITCODE -ne 1 -or ($lines -join ' ') -notmatch '^no crontab for ') { throw "Could not read crontab: $lines" }
      $lines = @()
    }
    $kept = @($lines | Where-Object { -not "$_".TrimEnd().EndsWith($schedule.tag) })
    if ($Remove -and $kept.Count -eq $lines.Count) { return }
    if (-not $Remove) { $kept += $schedule.line }
    ($kept -join "`n") | & crontab -
    if ($LASTEXITCODE -ne 0) { throw 'Could not update the heartbeat entry in crontab.' }
  }
}
