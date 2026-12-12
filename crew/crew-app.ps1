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
    if ($state.PSObject.Properties['projects'] -and $state.version) { return 'ready' }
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

function Get-CrewControlRoomProcess([int]$ProcessId, [int]$ExpectedPort = $Port) {
  if ($ProcessId -le 0) { return }
  $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
  if (-not $process -or $process.ProcessName -ne 'pwsh') { return }
  if ($IsWindows) {
    $command = (Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$ProcessId").CommandLine
  } elseif ($IsLinux -and [IO.File]::Exists("/proc/$ProcessId/cmdline")) {
    $command = [IO.File]::ReadAllText("/proc/$ProcessId/cmdline").Replace([string][char]0, ' ')
  } else { $command = & ps -ww -p $ProcessId -o command= }
  $quoted = [regex]::Escape($dashboard)
  if ($command -match "\s-File\s+['\x22]?$quoted['\x22]?\s+-Port\s+$ExpectedPort\s*$") { $process }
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
    $receipt = if (Test-Path -LiteralPath $receiptPath -PathType Leaf) {
      try { Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String -ErrorAction Stop } catch { }
    }
    if ($Stop) {
      $owned = if ($receipt.port -eq $Port -and $receipt.pid -is [ValueType]) { Get-CrewControlRoomProcess $receipt.pid }
      if (-not $owned -or $owned.StartTime.ToUniversalTime().ToString('o') -cne $receipt.startTime) {
        Write-Output "No Control Room started by crew app is recorded on port $Port."
      } else {
        $owned.Kill(); $null = $owned.WaitForExit(2000)
        Remove-Item -LiteralPath $receiptPath
        Write-Output 'Stopped the Control Room.'
      }
      exit 0
    }
    $status = Get-CrewControlRoomStatus
    if ($status -eq 'older') { throw 'An older Control Room is running. Stop it with Ctrl+C in the terminal that started it, then run crew app again.' }
    if ($status -ne 'ready') {
      if ($status -eq 'other' -or (Test-CrewControlRoomPort)) { throw "Port $Port is already in use. Choose another port with crew app -Port <port>." }
      $other = if ($receipt.port -and $receipt.port -ne $Port) { Get-CrewControlRoomProcess $receipt.pid $receipt.port }
      if ($other -and $other.StartTime.ToUniversalTime().ToString('o') -ceq $receipt.startTime) {
        throw "Stop the existing Control Room with crew app -Port $($receipt.port) -Stop before starting another."
      }
      $timer = [Diagnostics.Stopwatch]::StartNew()
      $launcherPid = Start-CrewDetachedScript $dashboard @('-Port', [string]$Port)
      $ready = $false
      do {
        $server = if ($IsWindows) {
          Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId=$launcherPid AND Name='pwsh.exe'" |
            ForEach-Object { Get-CrewControlRoomProcess $_.ProcessId } | Select-Object -First 1
        } else { Get-CrewControlRoomProcess $launcherPid }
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
