$script:CrewTelemetryPhases = @{}
$script:CrewTelemetryPruned = $false
$script:CrewTelemetryOptOut = $false

function Test-CrewTelemetry($Cfg) {
  if ($script:CrewTelemetryOptOut -or $env:CREW_TELEMETRY -eq '0') { return $false }
  if ($null -eq $Cfg) { return $true }
  $telemetry = ($Cfg.PSObject.Properties['telemetry'])?.Value
  return $null -eq $telemetry -or ($telemetry.PSObject.Properties['enabled'])?.Value -ne $false
}

function Get-CrewCategory([string]$Text, [string]$Mode) {
  # Review mode wins; otherwise match whole words in priority order, except for the indicated prefixes.
  if ($Mode -eq 'review') { return 'review' }
  switch -Regex ($Text) {
    '\b(tests?|pester)\b' { return 'tests' }
    '\b(readme|docs|guide|changelog)\b' { return 'docs' }
    '\b(fix|bug|crash|regression)\b' { return 'bugfix' }
    '\b(refactor|rename|cleanup)\b' { return 'refactor' }
    '\bsummar' { return 'summary' }
    '\b(research\b|investigate\b|diagnos)' { return 'research' }
    default { return 'feature' }
  }
}

function Write-CrewTelemetry([string]$Stream, [hashtable]$Fields) {
  try {
    $now = [DateTimeOffset]::UtcNow
    $Fields.ts = $now.ToUnixTimeMilliseconds()
    $dir = Join-Path $script:CrewDir 'telemetry'
    $null = [IO.Directory]::CreateDirectory($dir)
    $path = Join-Path $dir "$Stream-$($now.ToString('yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)).jsonl"
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Fields | ConvertTo-Json -Depth 8 -Compress -ErrorAction Stop) + "`n")
    # Writers lock the file (readers may share it) so concurrent processes never interleave lines; a writer holds it for microseconds.
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
      try {
        $file = [IO.File]::Open($path, 'Append', 'Write', 'Read')
        try { $file.Write($bytes, 0, $bytes.Length) } finally { $file.Dispose() }
        break
      } catch [IO.IOException] {
        if ($attempt -lt 4) { Start-Sleep -Milliseconds (5 * ($attempt + 1)) }
      }
    }
  } catch { }
}

function Write-CrewEvent([string]$JobId, [string]$Type, [hashtable]$Fields = @{}, $Cfg) {
  try {
    if (-not (Test-CrewTelemetry ($Cfg ?? (Read-CrewConfig)))) { return }
    $entry = $Fields.Clone()
    $entry.jobId = $JobId; $entry.type = $Type
    Write-CrewTelemetry 'events' $entry
  } catch { }
}

function Start-CrewPhase([string]$Name, $Cfg) {
  if (Test-CrewTelemetry $Cfg) { return [Diagnostics.Stopwatch]::StartNew() }
}

function Stop-CrewPhase([string]$Name, $Timer, [string]$JobId, $Cfg) {
  if ($null -eq $Timer) { return }
  $Timer.Stop()
  $script:CrewTelemetryPhases[$Name] = $Timer.ElapsedMilliseconds
  Write-CrewEvent -JobId $JobId -Type 'phase.end' -Fields @{ name = $Name; durationMs = $Timer.ElapsedMilliseconds } -Cfg $Cfg
}

function Remove-CrewTelemetryExpired($Cfg) {
  if ($script:CrewTelemetryPruned -or -not (Test-CrewTelemetry $Cfg)) { return }
  $script:CrewTelemetryPruned = $true
  try {
    $retention = $Cfg.telemetry.retentionDays
    if (($retention -isnot [int] -and $retention -isnot [long]) -or $retention -lt 1) { return }
    $cutoff = [datetime]::UtcNow.Date.AddDays(-$retention)
    $dir = Join-Path $script:CrewDir 'telemetry'
    foreach ($file in Get-ChildItem -LiteralPath $dir -File -Filter '*.jsonl' -ErrorAction SilentlyContinue) {
      if ($file.Name -cmatch '^(events|system|network)-(\d{8})\.jsonl$') {
        $date = [datetime]::MinValue
        if ([datetime]::TryParseExact($Matches[2], 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$date) -and $date -lt $cutoff) {
          Remove-Item -LiteralPath $file.FullName -ErrorAction SilentlyContinue
        }
      }
    }
  } catch { }
}

function New-CrewProbeClient {
  $handler = [Net.Http.HttpClientHandler]::new()
  $handler.AllowAutoRedirect = $false
  $handler.UseProxy = $false
  return [Net.Http.HttpClient]::new($handler)
}

function Get-CrewOllamaPs {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Matches the Ollama /api/ps endpoint.')]
  param($Cfg, [int]$TimeoutMs = 3000)
  try {
    $Cfg = $Cfg ?? (Read-CrewConfig)
    if (-not (Test-CrewTelemetry $Cfg)) { return $null }
    $client = New-CrewProbeClient
    $cancel = [Threading.CancellationTokenSource]::new($TimeoutMs)
    try {
      $url = "$(Get-CrewOllamaUrl $Cfg)/api/ps"
      $data = $client.GetStringAsync($url, $cancel.Token).GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop
      if ($null -ne $data.models) { return ,@($data.models | Select-Object -Property name, size, size_vram) }
    } finally { $cancel.Dispose(); $client.Dispose() }
  } catch { }
  return $null
}

function ConvertTo-CrewOllamaSample($Models, $Cfg) {
  if ($null -eq $Models) { return $null }
  $configuredModels = @(foreach ($tier in $Cfg.tiers.PSObject.Properties.Value) {
    foreach ($property in 'model', 'baseModel') {
      $name = ($tier.PSObject.Properties[$property])?.Value
      if ($name) { $name }
    }
  })
  return ,@($Models | ForEach-Object {
    $sample = @{ name = 'other'; sizeMB = $null; vramMB = $null }
    if ($_.name -cin $configuredModels) { $sample.name = $_.name }
    $size = 0L; $vram = 0L
    if ([long]::TryParse([string]$_.size, [ref]$size)) { $sample.sizeMB = [math]::Round($size / 1MB, 2) }
    if ([long]::TryParse([string]$_.size_vram, [ref]$vram)) { $sample.vramMB = [math]::Round($vram / 1MB, 2) }
    $sample
  })
}

function Invoke-CrewProbeCommand([string]$Command, [string[]]$Arguments, [int]$TimeoutMs = 2900) {
  try {
    $application = Get-Command -Name $Command -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $info = [Diagnostics.ProcessStartInfo]::new($application.Source)
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    $cancel = [Threading.CancellationTokenSource]::new($TimeoutMs)
    try {
      $stdout = $process.StandardOutput.ReadToEndAsync($cancel.Token)
      $stderr = $process.StandardError.ReadToEndAsync($cancel.Token)
      $exit = $process.WaitForExitAsync($cancel.Token)
      $null = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($stdout, $stderr, $exit)).WaitAsync($cancel.Token).GetAwaiter().GetResult()
      $text = $stdout.GetAwaiter().GetResult()
      $null = $stderr.GetAwaiter().GetResult()
      if ($process.ExitCode -eq 0) { return $text }
    } finally {
      try { if (-not $process.HasExited) { $process.Kill($true) } }
      finally { $cancel.Dispose(); $process.Dispose() }
    }
  } catch { }
}

function Start-CrewSnapshot([string]$Snapshot, [string]$Reason, [string]$JobId, [string]$RepoPath, $Cfg) {
  if (-not (Test-CrewTelemetry $Cfg)) { return }
  try {
    $pwsh = Get-PwshPath
    $snapshotScript = Join-Path $script:CrewDir 'crew-snapshot.ps1'
    $arguments = @('-Snapshot', $Snapshot, '-Reason', $Reason, '-JobId', $JobId)
    if ($RepoPath) { $arguments += @('-RepoPath', $RepoPath) }
    if ($IsWindows) {
      if ($RepoPath) { $arguments[-1] = '"' + ($RepoPath -replace '(\\+)$', '$1$1') + '"' }
      $launch = Get-CrewHeadlessLaunch -Pwsh $pwsh -ScriptPath $snapshotScript -ScriptArgs $arguments
      Start-Process -FilePath $launch.FilePath -ArgumentList $launch.ArgumentList -WorkingDirectory $script:CrewDir -WindowStyle Hidden -ErrorAction Stop
    } elseif ($IsLinux -and (Get-Command setsid -CommandType Application -ErrorAction SilentlyContinue)) {
      & /bin/sh -c 'cd -- "$1" || exit; shift; setsid -f "$@" </dev/null >/dev/null 2>&1' sh $script:CrewDir $pwsh -NoProfile -File $snapshotScript @arguments
    } else {
      & /bin/sh -c 'cd -- "$1" || exit; shift; nohup "$@" </dev/null >/dev/null 2>&1 &' sh $script:CrewDir $pwsh -NoProfile -File $snapshotScript @arguments
    }
  } catch { }
}

function Get-CrewCpuTickSample {
  $line = [IO.File]::ReadLines('/proc/stat') | Select-Object -First 1
  return @($line.Trim() -split '\s+' | Select-Object -Skip 1 -First 8 | ForEach-Object { [long]$_ })
}

function Get-CrewHostSample {
  $sample = @{ cpuPct = $null; ramUsedMB = $null; ramTotalMB = $null }
  if ($IsWindows) {
    try {
      $value = (Get-CimInstance Win32_Processor -OperationTimeoutSec 2 -ErrorAction Stop | Measure-Object LoadPercentage -Average).Average
      if ($null -ne $value) { $sample.cpuPct = [double]$value }
    } catch { }
    try {
      $memory = Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 2 -ErrorAction Stop
      if ($memory) {
        $sample.ramTotalMB = [math]::Round($memory.TotalVisibleMemorySize / 1KB, 2)
        $sample.ramUsedMB = [math]::Round(($memory.TotalVisibleMemorySize - $memory.FreePhysicalMemory) / 1KB, 2)
      }
    } catch { }
  } elseif ($IsLinux) {
    try {
      $before = Get-CrewCpuTickSample
      Start-Sleep -Milliseconds 100
      $after = Get-CrewCpuTickSample
      $total = ($after | Measure-Object -Sum).Sum - ($before | Measure-Object -Sum).Sum
      if ($total -gt 0) { $sample.cpuPct = [math]::Round(100 * (1 - ($after[3] + $after[4] - $before[3] - $before[4]) / $total), 2) }
    } catch { }
    try {
      $memory = [IO.File]::ReadAllText('/proc/meminfo')
      $total = [regex]::Match($memory, '(?m)^MemTotal:\s+(\d+)').Groups[1].Value
      $available = [regex]::Match($memory, '(?m)^MemAvailable:\s+(\d+)').Groups[1].Value
      if ($total) { $sample.ramTotalMB = [math]::Round([long]$total / 1KB, 2) }
      if ($total -and $available) { $sample.ramUsedMB = [math]::Round(([long]$total - [long]$available) / 1KB, 2) }
    } catch { }
  } elseif ($IsMacOS) {
    try {
      $cpu = Invoke-CrewProbeCommand 'top' @('-l', '2', '-s', '1', '-n', '0')
      $idle = [regex]::Matches($cpu, '([\d.]+)% idle') | Select-Object -Last 1
      if ($idle) { $sample.cpuPct = [math]::Round(100 - [double]$idle.Groups[1].Value, 2) }
    } catch { }
    try {
      $total = Invoke-CrewProbeCommand 'sysctl' @('-n', 'hw.memsize')
      if ($total) { $sample.ramTotalMB = [math]::Round([long]$total / 1MB, 2) }
      $memory = Invoke-CrewProbeCommand 'vm_stat' @()
      $pageSize = [regex]::Match($memory, 'page size of (\d+)').Groups[1].Value
      $free = [regex]::Match($memory, '(?m)^Pages free:\s+(\d+)').Groups[1].Value
      $inactive = [regex]::Match($memory, '(?m)^Pages inactive:\s+(\d+)').Groups[1].Value
      if ($total -and $pageSize -and $free -and $inactive) {
        $sample.ramUsedMB = [math]::Round(([long]$total - [long]$pageSize * ([long]$free + [long]$inactive)) / 1MB, 2)
      }
    } catch { }
  }
  return $sample
}

function Get-CrewGpuSample {
  try {
    $output = Invoke-CrewProbeCommand 'nvidia-smi' @('--query-gpu=utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw', '--format=csv,noheader,nounits')
    if (-not $output) { return $null }
    $row = ($output -split '\r?\n')[0] | ConvertFrom-Csv -Header utilPct, vramUsedMB, vramTotalMB, tempC, powerW
    $gpu = @{}
    foreach ($field in $row.PSObject.Properties) {
      $value = 0.0
      $gpu[$field.Name] = if ([double]::TryParse($field.Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) { $value }
    }
    return $gpu
  } catch { }
}

function Get-CrewPowerSample {
  if (-not $IsWindows) { return $null }
  $power = @{ onAC = $null; batteryPct = $null; plan = $null }
  try {
    $battery = Get-CimInstance Win32_Battery -OperationTimeoutSec 2 -ErrorAction Stop | Select-Object -First 1
    if ($battery) {
      $power.batteryPct = $battery.EstimatedChargeRemaining
      if ($battery.BatteryStatus -in 2, 6, 7, 8, 9) { $power.onAC = $true }
      elseif ($battery.BatteryStatus -in 1, 4, 5) { $power.onAC = $false }
    }
  } catch { }
  try {
    $plan = Invoke-CrewProbeCommand 'powercfg.exe' @('/getactivescheme')
    $scheme = [regex]::Match([string]$plan, '(?i)\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b').Value
    $power.plan = switch ($scheme) {
      '381b4222-f694-41f0-9685-ff5bb260df2e' { 'balanced' }
      '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' { 'high-performance' }
      'a1841308-3541-4fab-bc81-f71556f20b4a' { 'power-saver' }
      'e9a42b02-d5df-448d-aa00-03f14749eb61' { 'ultimate' }
      default { 'custom' }
    }
  } catch { }
  return $power
}

function Get-CrewDiskFree([string]$Path) {
  if (-not $Path) { return $null }
  try {
    $root = if ($IsWindows) { [IO.Path]::GetPathRoot($Path) } else { $Path }
    if (-not $root) { return $null }
    return [math]::Round([IO.DriveInfo]::new($root).AvailableFreeSpace / 1GB, 2)
  } catch { }
}

function Write-CrewSystemSnapshot([ValidateSet('job_start', 'job_end', 'heartbeat')][string]$Reason, [string]$JobId, [string]$RepoPath, $Cfg) {
  try {
    $Cfg = $Cfg ?? (Read-CrewConfig)
    if (-not (Test-CrewTelemetry $Cfg)) { return }
    $sample = Get-CrewHostSample
    $sample.reason = $Reason
    if ($JobId) { $sample.jobId = $JobId }
    $sample.gpu = Get-CrewGpuSample
    $sample.diskFreeGB = @{ crew = (Get-CrewDiskFree $script:CrewDir); repo = (Get-CrewDiskFree $RepoPath) }
    $sample.power = Get-CrewPowerSample
    $models = Get-CrewOllamaPs $Cfg
    $sample.ollama = @{ up = ($null -ne $models); loaded = (ConvertTo-CrewOllamaSample $models $Cfg) }
    $sample.runningJobs = $null
    try {
      $sample.runningJobs = @(Read-CrewJobs | Where-Object { Test-JobAlive $_ }).Count
    } catch { }
    Write-CrewTelemetry 'system' $sample
  } catch { }
}

function Start-CrewHttpProbe($Client, $Probe, $Token, $Method) {
  $Probe.request = [Net.Http.HttpRequestMessage]::new($Method, $Probe.uri)
  $Probe.timer.Restart()
  $Probe.task = $Client.SendAsync($Probe.request, 'ResponseHeadersRead', $Token)
}

function Get-CrewBandwidthSample($Cfg, $Client, $Timeout) {
  $minutes = $Cfg.telemetry.bandwidthProbeMinutes ?? 60
  if ($minutes -le 0) { return $null }
  try {
    $dir = Join-Path $script:CrewDir 'telemetry'
    $null = [IO.Directory]::CreateDirectory($dir)
    $file = [IO.File]::Open((Join-Path $dir 'state.json'), 'OpenOrCreate', 'ReadWrite', 'None')
    try {
      $reader = [IO.StreamReader]::new($file, [Text.Encoding]::UTF8, $false, 1024, $true)
      try { $state = $reader.ReadToEnd() | ConvertFrom-Json -ErrorAction Stop } catch { $state = $null }
      finally { $reader.Dispose() }
      $now = [DateTimeOffset]::UtcNow
      if ($state.bandwidthTs -gt $now.AddMinutes(-$minutes).ToUnixTimeMilliseconds()) { return $null }
      $url = $Cfg.telemetry.bandwidthUrl ?? 'https://speed.cloudflare.com/__down?bytes=5000000'
      $cancel = [Threading.CancellationTokenSource]::new($Timeout)
      $timer = [Diagnostics.Stopwatch]::StartNew()
      try {
        $response = $Client.GetAsync($url, 'ResponseHeadersRead', $cancel.Token).GetAwaiter().GetResult()
        try {
          $null = $response.EnsureSuccessStatusCode()
          $body = $response.Content.ReadAsStreamAsync($cancel.Token).GetAwaiter().GetResult()
          $buffer = [byte[]]::new(65536)
          $bytes = 0L
          while (($count = $body.ReadAsync($buffer, 0, $buffer.Length, $cancel.Token).GetAwaiter().GetResult()) -gt 0) { $bytes += $count }
        } finally { $response.Dispose() }
      } finally { $cancel.Dispose() }
      $ms = [math]::Max(1, $timer.ElapsedMilliseconds)
      $stateBytes = [Text.Encoding]::UTF8.GetBytes('{"bandwidthTs":' + $now.ToUnixTimeMilliseconds() + '}')
      $file.SetLength(0); $file.Position = 0; $file.Write($stateBytes, 0, $stateBytes.Length)
      return @{ bytes = $bytes; ms = $ms; mbps = [math]::Round($bytes * 8 / (1000 * $ms), 2) }
    } finally { $file.Dispose() }
  } catch { }
}

function Write-CrewNetworkSnapshot([ValidateSet('codex_start', 'heartbeat')][string]$Reason, [string]$JobId, $Cfg) {
  try {
    $Cfg = $Cfg ?? (Read-CrewConfig)
    if (-not (Test-CrewTelemetry $Cfg)) { return }
    $timeout = [timespan]::FromSeconds($Cfg.telemetry.probeTimeoutSec ?? 5)
    $endpoints = $Cfg.telemetry.endpoints ?? @('https://api.openai.com', 'https://chatgpt.com', 'https://api.anthropic.com', 'https://github.com')
    $ollamaUrl = Get-CrewOllamaUrl $Cfg
    $endpoints = @($endpoints) + @($ollamaUrl)
    $sample = @{ reason = $Reason; offline = $true }
    if ($JobId) { $sample.jobId = $JobId }
    $client = New-CrewProbeClient
    $cancel = [Threading.CancellationTokenSource]::new($timeout)
    try {
      $probes = foreach ($endpoint in $endpoints | Select-Object -Unique) {
        $uri = $null
        $result = @{ host = $null; dnsMs = $null; tcpMs = $null; ttfbMs = $null; ok = $false; status = 0; error = 'invalid_endpoint' }
        $probe = @{ result = $result; task = $null; ollama = ($endpoint -eq $ollamaUrl) }
        if ([uri]::TryCreate([string]$endpoint, [UriKind]::Absolute, [ref]$uri) -and $uri.Scheme -in 'http', 'https') {
          $probe.uri = $uri; $result.host = $uri.IdnHost; $result.error = 'dns'
          $probe.timer = [Diagnostics.Stopwatch]::StartNew()
          try { $probe.task = [Net.Dns]::GetHostAddressesAsync($uri.IdnHost, $cancel.Token) } catch { }
        }
        $probe
      }
      $pending = @($probes | Where-Object { $_.task })
      while ($pending.Count -and -not $cancel.IsCancellationRequested) {
        try { $null = [Threading.Tasks.Task]::WhenAny([Threading.Tasks.Task[]]$pending.task).WaitAsync($cancel.Token).GetAwaiter().GetResult() }
        catch { break }
        $pending = @(foreach ($probe in $pending) {
          $task = $probe.task
          if (-not $task.IsCompleted) { $probe; continue }
          $probe.task = $null
          $result = $probe.result
          try {
            $value = $task.GetAwaiter().GetResult()
            switch ($result.error) {
              'dns' {
                if (-not $value) { break }
                $result.dnsMs = $probe.timer.ElapsedMilliseconds
                if (-not $probe.ollama -and -not $probe.uri.IsLoopback) {
                  foreach ($address in $value) {
                    $ip = if ($address.IsIPv4MappedToIPv6) { $address.MapToIPv4() } else { $address }
                    if (-not [Net.IPAddress]::IsLoopback($ip)) { $sample.offline = $false; break }
                  }
                }
                $result.error = 'tcp'; $probe.timer.Restart()
                $probe.tcp = [Net.Sockets.TcpClient]::new()
                $probe.task = $probe.tcp.ConnectAsync([Net.IPAddress[]]$value, $probe.uri.Port, $cancel.Token).AsTask()
              }
              'tcp' {
                $probe.tcp.Dispose(); $probe.tcp = $null
                $result.tcpMs = $probe.timer.ElapsedMilliseconds; $result.error = 'http'
                Start-CrewHttpProbe -Client $client -Probe $probe -Token $cancel.Token -Method ([Net.Http.HttpMethod]::Head)
              }
              'http' {
                try {
                  if ($probe.request.Method -eq [Net.Http.HttpMethod]::Head -and [int]$value.StatusCode -in 405, 501) {
                    $probe.request.Dispose()
                    Start-CrewHttpProbe -Client $client -Probe $probe -Token $cancel.Token -Method ([Net.Http.HttpMethod]::Get)
                  } else {
                    $result.ttfbMs = $probe.timer.ElapsedMilliseconds; $result.ok = $value.IsSuccessStatusCode
                    $result.status = [int]$value.StatusCode
                    $result.error = if (-not $result.ok) { 'http_status' }
                  }
                } finally { $value.Dispose() }
              }
            }
          } catch {
            if ($cancel.IsCancellationRequested) { $result.error += '_timeout' }
          }
          if ($probe.task) { $probe }
        })
      }
      foreach ($probe in $pending) { $probe.result.error += '_timeout' }
      foreach ($probe in $probes) {
        if ($probe.tcp) { $probe.tcp.Dispose() }
        if ($probe.request) {
          if ($probe.task.IsCompletedSuccessfully) { $probe.task.Result.Dispose() }
          $probe.request.Dispose()
        }
      }
      $sample.endpoints = @($probes | ForEach-Object { $_.result })
      if ($Reason -eq 'heartbeat' -and -not $sample.offline) { $sample.bandwidth = Get-CrewBandwidthSample -Cfg $Cfg -Client $client -Timeout $timeout }
      Write-CrewTelemetry 'network' $sample
    } finally { $cancel.Dispose(); $client.Dispose() }
  } catch { }
}

