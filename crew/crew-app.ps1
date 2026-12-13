#Requires -Version 7.5
[CmdletBinding()]
param([ValidateRange(1, 65535)][int]$Port = 4777, [switch]$NoWindow, [switch]$Stop, [switch]$Shortcut)

. (Join-Path $PSScriptRoot 'crew-lib.ps1')
$ErrorActionPreference = 'Stop'
$url = "http://127.0.0.1:$Port"
$dashboard = Join-Path $PSScriptRoot 'crew-dashboard.ps1'
$receiptPath = Join-Path $PSScriptRoot 'locks' 'control-room.json'

function Get-CrewControlRoomStatus {
  try {
    $state = Invoke-RestMethod -Uri "$url/api/state" -NoProxy -MaximumRedirection 0 -ConnectionTimeoutSeconds 2 -OperationTimeoutSeconds 2
    if ($state.PSObject.Properties['projects'] -and $state.version) {
      if ($state.build -ceq $build) { return 'ready' }
      return 'older'
    }
    if (-not $state.PSObject.Properties['projects'] -and ($state.version -or ($state.PSObject.Properties['jobs'] -and $state.PSObject.Properties['dispatcher']))) { return 'older' }
    return 'other'
  } catch { return 'unavailable' }
}

function Test-CrewControlRoomPort {
  $socket = [Net.Sockets.TcpClient]::new()
  try { return ($socket.ConnectAsync('127.0.0.1', $Port).Wait(500) -and $socket.Connected) }
  catch { return $false }
  finally { $socket.Dispose() }
}

function Open-CrewControlRoom {
  $arguments = @("--app=$url", '--window-size=1360,860')
  if ($IsWindows) {
    foreach ($browser in @(@{ exe = 'msedge.exe'; path = 'Microsoft/Edge/Application/msedge.exe' }, @{ exe = 'chrome.exe'; path = 'Google/Chrome/Application/chrome.exe' })) {
      $candidates = @(foreach ($root in 'HKCU:', 'HKLM:') {
        foreach ($key in 'SOFTWARE/Microsoft/Windows/CurrentVersion/App Paths', 'SOFTWARE/WOW6432Node/Microsoft/Windows/CurrentVersion/App Paths') {
          $item = Get-Item -LiteralPath (Join-Path $root $key $browser.exe) -ErrorAction SilentlyContinue
          if ($item) { $item.GetValue('') }
        }
      }) + @(foreach ($root in $env:ProgramFiles, [Environment]::GetEnvironmentVariable('ProgramFiles(x86)'), $env:LOCALAPPDATA) {
        if ($root) { Join-Path $root $browser.path }
      })
      foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
          try { Start-Process -FilePath $candidate -ArgumentList $arguments; return } catch { }
        }
      }
    }
    Start-Process -FilePath $url
  } elseif ($IsMacOS) {
    & open -na 'Google Chrome' --args @arguments 2>$null
    if ($LASTEXITCODE -ne 0) { & open $url }
  } else {
    foreach ($name in 'google-chrome', 'chromium', 'microsoft-edge') {
      $browser = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($browser) { try { Start-Process -FilePath $browser.Source -ArgumentList $arguments; return } catch { } }
    }
    & xdg-open $url
  }
}

try {
  $lock = Enter-CrewLock -Name 'control-room' -TimeoutMs 16000
  try {
    $receipt = Get-CrewControlRoomReceipt $receiptPath
    if ($Stop) {
      $owned = if ($receipt.port -eq $Port) { Get-CrewOwnedControlRoom $receipt $dashboard }
      if (-not $owned) {
        Write-Output "No Control Room started by crew app is recorded on port $Port."
      } else {
        Stop-CrewControlRoom $owned $receiptPath
        Write-Output 'Stopped the Control Room.'
      }
      exit 0
    }
    $build = Get-CrewControlRoomBuild
    $status = Get-CrewControlRoomStatus
    if ($status -eq 'older') {
      $owned = if ($receipt.port -eq $Port) { Get-CrewOwnedControlRoom $receipt $dashboard }
      if (-not $owned) { throw 'An older Control Room is running. Stop it with Ctrl+C in the terminal that started it, then run crew app again.' }
      Stop-CrewControlRoom $owned $receiptPath
      $status = 'unavailable'
    }
    if ($status -ne 'ready') {
      if ($status -eq 'other' -or (Test-CrewControlRoomPort)) { throw "Port $Port is already in use. Choose another port with crew app -Port <port>." }
      $other = if ($receipt.port -and $receipt.port -ne $Port) { Get-CrewOwnedControlRoom $receipt $dashboard }
      if ($other) {
        throw "Stop the existing Control Room with crew app -Port $($receipt.port) -Stop before starting another."
      }
      $timer = [Diagnostics.Stopwatch]::StartNew()
      $launcherPid = Start-CrewDetachedScript $dashboard @('-Port', [string]$Port)
      $ready = $false
      do {
        $server = if ($IsWindows) {
          Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId=$launcherPid AND Name='pwsh.exe'" |
            ForEach-Object { Get-CrewControlRoomProcess -ProcessId $_.ProcessId -ExpectedPort $Port -Dashboard $dashboard } | Select-Object -First 1
        } else { Get-CrewControlRoomProcess -ProcessId $launcherPid -ExpectedPort $Port -Dashboard $dashboard }
        if ($server -and (Get-CrewControlRoomStatus) -eq 'ready' -and -not $server.HasExited) { $ready = $true; break }
        Start-Sleep -Milliseconds 100
      } while ($timer.ElapsedMilliseconds -lt 13000)
      if (-not $ready -or $timer.ElapsedMilliseconds -ge 15000) {
        if ($server -and -not $server.HasExited) { $server.Kill() }
        throw "Control Room did not start on port $Port."
      }
      Write-CrewFileAtomic $receiptPath (@{ pid = $server.Id; port = $Port; startTime = $server.StartTime.ToUniversalTime().ToString('o') } | ConvertTo-Json -Compress)
    }
  } finally { Exit-CrewLock $lock }
  Write-Output "Crew Control Room: $url"
  if (-not $NoWindow) { Open-CrewControlRoom }
} catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  # The Start menu shortcut has no terminal, so show the problem in a message box.
  if ($Shortcut -and $IsWindows) { $null = (New-Object -ComObject WScript.Shell).Popup($_.Exception.Message, 0, 'Crew Control Room', 48) }
  exit 1
}
