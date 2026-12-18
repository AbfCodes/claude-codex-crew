# End-to-end tests for the crew scripts. Use run.sh or run.ps1 to set up an isolated home folder.
param([string]$Pkg)
$ErrorActionPreference = 'Continue'
$expectedChecks = if ($IsWindows) { 339 } else { 333 }
$pass = 0; $fail = 0
$checksRun = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  $script:checksRun++
  if ($Ok) { $script:pass++; Write-Output "PASS  $Name" } else { $script:fail++; Write-Output "FAIL  $Name  $Detail" }
}
function Invoke-TestSection([string]$SectionName, [scriptblock]$SectionBody) {
  Write-Output "=== $SectionName ==="
  try { . $SectionBody } catch {
    $script:fail++
    Write-Output "FAIL  section '$SectionName' stopped: $($_.Exception.Message)"
  }
}
function Stop-TestDispatcher {
  if (-not (Test-CrewDispatcherRunning)) { return }
  $started = Select-String -LiteralPath $dispatchLog -Pattern 'dispatcher started \(pid (\d+)\)' | Select-Object -Last 1
  $dispatcher = Get-Process -Id ([int]$started.Matches[0].Groups[1].Value) -ErrorAction Stop
  $dispatcher.Kill()
  if (-not $dispatcher.WaitForExit(10000)) { throw 'Test dispatcher did not exit.' }
}
$claudeDir = $env:CLAUDE_CONFIG_DIR
$crew = Join-Path $claudeDir 'codex-crew'
$cli = Join-Path $crew 'crew.ps1'
$doctor = Join-Path $crew 'crew-doctor.ps1'
# pwsh puts $PSHOME first on PATH at startup, so find the stub folder by its codex command.
$testBin = Split-Path -Parent (Get-Command -Name codex -CommandType Application | Select-Object -First 1).Source
if ($IsWindows) {
  $env:LOCALAPPDATA = Join-Path $env:HOME 'AppData' 'Local'
  $env:APPDATA = Join-Path $env:HOME 'AppData' 'Roaming'
  $shimDir = Join-Path $env:LOCALAPPDATA 'Microsoft' 'WindowsApps'
  $shim = Join-Path $shimDir 'crew.cmd'
  Copy-Item -LiteralPath (Join-Path $testBin 'codex.cmd') -Destination (Join-Path $testBin 'claude.cmd')
  $env:PATH = "$shimDir;$env:PATH"
} else {
  New-Item -ItemType SymbolicLink -Path (Join-Path $testBin 'claude') -Target (Join-Path $testBin 'codex') | Out-Null
}
$task = Join-Path $crew 'codex-task.ps1'
$dispatchLog = Join-Path $crew 'dispatcher.log'
$env:STUB_SLEEP = '0'
$env:CREW_TELEMETRY = '0'
$portFinder = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$portFinder.Start()
$ollamaUrl = "http://localhost:$($portFinder.LocalEndpoint.Port)"
$portFinder.Stop()
$env:OLLAMA_HOST = $ollamaUrl

function Start-TestOllama {
  $server = Start-Job -ScriptBlock {
    $ErrorActionPreference = 'Stop'
    $listener = [Net.HttpListener]::new()
    $listener.Prefixes.Add("$using:ollamaUrl/")
    $listener.Start()
    try {
      while ($listener.IsListening) {
        $request = $listener.GetContext()
        if ($request.Request.HttpMethod -eq 'GET' -and $request.Request.Url.AbsolutePath -eq '/api/tags') {
          $body = [Text.Encoding]::UTF8.GetBytes('{"models":[{"name":"qwen3.5:4b"},{"name":"crew-qwen3.5-4b:latest"}]}')
          $request.Response.ContentType = 'application/json'
          $request.Response.ContentLength64 = $body.Length
          $request.Response.OutputStream.Write($body, 0, $body.Length)
        } elseif ($request.Request.Url.AbsolutePath -eq '/api/ps') {
          $body = [Text.Encoding]::UTF8.GetBytes('{"models":[{"name":"crew-qwen3.5-4b:latest","size":2097152,"size_vram":1048576},{"name":"qwen3.5:4b"},{"name":"private-ollama-model"}]}')
          $request.Response.ContentType = 'application/json'
          $request.Response.ContentLength64 = $body.Length
          $request.Response.OutputStream.Write($body, 0, $body.Length)
        } elseif ($request.Request.Url.AbsolutePath -eq '/sample') {
          if ($request.Request.HttpMethod -eq 'HEAD') { $request.Response.StatusCode = 405 }
          else {
            $body = [byte[]]::new(1024)
            $request.Response.ContentLength64 = $body.Length
            $request.Response.OutputStream.Write($body, 0, $body.Length)
          }
        } else { $request.Response.StatusCode = 404 }
        $request.Response.Close()
      }
    } finally { $listener.Close() }
  }
  $readyBy = (Get-Date).AddSeconds(15)
  do {
    if ($null -ne (Test-OllamaReady $cfg)) { return $server }
    Start-Sleep -Milliseconds 200
  } while ($server.State -notin 'Failed', 'Stopped' -and (Get-Date) -lt $readyBy)
  Receive-Job $server -ErrorAction Continue
  Remove-Job $server -Force
  throw 'Fake Ollama did not start.'
}

# Fake Codex session log with plan limits (10% of the 5-hour window used).
$day = Join-Path $env:CODEX_HOME 'sessions' (Get-Date).ToString('yyyy') (Get-Date).ToString('MM') (Get-Date).ToString('dd')
New-Item -ItemType Directory -Force $day | Out-Null
$reset = [DateTimeOffset]::Now.AddHours(1).ToUnixTimeSeconds(); $wreset = [DateTimeOffset]::Now.AddDays(3).ToUnixTimeSeconds()
'{"timestamp":"' + (Get-Date).ToUniversalTime().ToString('o') + '","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":10.0,"window_minutes":300,"resets_at":' + $reset + '},"secondary":{"used_percent":4.0,"window_minutes":10080,"resets_at":' + $wreset + '},"rate_limit_reached_type":null}}}' |
  Set-Content (Join-Path $day 'rollout-test.jsonl')

. Invoke-TestSection -SectionName 'install' -SectionBody {
$out = pwsh -NoProfile -File (Join-Path $Pkg 'install.ps1') -SetCodexModel 2>&1 | Out-String
Check 'installer finishes' ($out -match 'Done') $out
Check 'installer prints the doctor table' ($out -match 'Fix command' -and $out -match 'Disk space') $out
if ($IsWindows) { Check 'installer adds the crew command' ((Test-Path -LiteralPath $shim) -and (crew version) -eq '0.3.0') }
else { Check 'installer prints the crew alias' ($out -match "alias crew='pwsh -NoProfile -File .*crew.ps1'") $out }
if ($IsWindows) {
  $link = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $env:APPDATA 'Microsoft/Windows/Start Menu/Programs/Crew Control Room.lnk'))
  Check 'installer adds a Start menu shortcut to the installed app' ($link.Arguments.Contains((Join-Path $crew 'crew-app.ps1')) -and $link.IconLocation -match 'icon\.ico')
}
Check 'scripts copied' (Test-Path (Join-Path $crew 'crew-lib.ps1'))
$md = Get-Content (Join-Path $claudeDir 'CLAUDE.md') -Raw
Check 'rules added once' (([regex]::Matches($md, 'codex-crew:start')).Count -eq 1)
Check 'rules use forward-slash paths' ($md.Contains($crew.Replace('\', '/') + '/codex-task.ps1') -and $md -notmatch '\\codex-task') ''
$st = (Get-Content (Join-Path $claudeDir 'settings.json') -Raw | ConvertFrom-Json).statusLine.command
Check 'status line set' ($st -match 'crew-statusline.ps1') $st
Check 'codex model set' ((Get-Content (Join-Path $env:CODEX_HOME 'config.toml') -Raw) -match 'model = ')
$configFile = Join-Path $crew 'crew.json'
$priorConfig = Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json -AsHashtable
$priorConfig.Remove('version')
$priorConfig['maxConcurrent'] = 2
$priorConfig | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $configFile -Encoding utf8NoBOM
$out2 = pwsh -NoProfile -File (Join-Path $Pkg 'install.ps1') 2>&1 | Out-String
Check 'reinstall finishes' ($LASTEXITCODE -eq 0 -and $out2 -match 'Done') $out2
$md2 = Get-Content (Join-Path $claudeDir 'CLAUDE.md') -Raw
Check 'reinstall keeps one rules block' (([regex]::Matches($md2, 'codex-crew:start')).Count -eq 1)
$cfg = Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json
Check 'reinstall updates version without resetting settings' ($cfg.version -eq '0.3.0' -and $cfg.maxConcurrent -eq 2)
$cfg.maxConcurrent = 3
$cfg.ollamaUrl = $ollamaUrl
$cfg.PSObject.Properties.Remove('dispatcherPollSeconds')
$cfg.PSObject.Properties.Remove('dispatcherLimitedPollSeconds')
$cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $configFile
. (Join-Path $crew 'crew-lib.ps1')
$cfg = Read-CrewConfig
$usageLog = Join-Path $day 'rollout-test.jsonl'
$usageText = [IO.File]::ReadAllText($usageLog)
Add-Content -LiteralPath $usageLog -Value '{"timestamp":"2026-01-01T00:00:00Z","payload":{"rate_limits":{"primary":null,"secondary":null}}}'
Check 'an empty limit reading keeps the last known Codex usage' ((Get-CodexUsage).fiveHour -eq 10)
[IO.File]::WriteAllText($usageLog, $usageText)
}

. Invoke-TestSection -SectionName 'crew commands and doctor' -SectionBody {
$version = pwsh -NoProfile -File $cli version
Check 'crew version prints the config version' ($LASTEXITCODE -eq 0 -and $version -eq '0.3.0')
$helpText = pwsh -NoProfile -File $cli help | Out-String
Check 'crew help lists commands' ($LASTEXITCODE -eq 0 -and $helpText -match 'Usage: crew' -and $helpText -match 'doctor' -and $helpText -match 'verdict' -and $helpText -match 'analyze') $helpText
$unknown = pwsh -NoProfile -File $cli invalid | Out-String
Check 'unknown crew command prints help and exits 4' ($LASTEXITCODE -eq 4 -and $unknown -match 'Unknown subcommand' -and $unknown -match 'Usage: crew') $unknown
$verdictOut = pwsh -NoProfile -File $cli verdict no-such-job -Result accepted 2>&1 | Out-String
Check 'crew verdict forwards to codex-jobs and rejects an unknown job' ($LASTEXITCODE -eq 4 -and $verdictOut -match 'Unknown job ID') $verdictOut
$singleOption = pwsh -NoProfile -File $cli analyze -Json 2>&1 | Out-String
Check 'a single option reaches the subcommand whole' (Test-Json -Json $singleOption -ErrorAction SilentlyContinue) $singleOption
$analyzeOut = pwsh -NoProfile -File $cli analyze -Since 1h -Json 2>&1 | Out-String
Check 'crew analyze forwards to the analyzer' ($LASTEXITCODE -eq 0 -and ($analyzeOut | ConvertFrom-Json).since -eq '1h') $analyzeOut

$lockDir = Join-Path $crew 'locks'
$null = [IO.Directory]::CreateDirectory($lockDir)
$staleLock = Join-Path $lockDir 'doctor-test.lock'
[IO.File]::WriteAllText($staleLock, '2147483647')
$snapshotPaths = @($claudeDir, $env:CODEX_HOME)
$beforeDoctor = Get-ChildItem -LiteralPath $snapshotPaths -File -Recurse -Force | Get-FileHash | Sort-Object -Property Path | ConvertTo-Json
$present = pwsh -NoProfile -File $cli doctor | Out-String
Check 'crew doctor recognizes signed-in stubs and reports an action' ($LASTEXITCODE -eq 1 -and $present -match 'Codex\s+OK\s+Signed in' -and
  $present -match 'Claude CLI\s+OK\s+Signed in' -and $present -match 'Locks\s+action needed') $present
$savedPath = $env:PATH
try {
  $env:PATH = $env:HOME
  $missingTools = & (Get-PwshPath) -NoProfile -File $doctor | Out-String
  Check 'doctor skips missing tools and prints its table' ($LASTEXITCODE -eq 1 -and $missingTools -match 'Check\s+Status\s+Detail\s+Fix command' -and
    $missingTools -match 'Git\s+action needed\s+not on PATH' -and $missingTools -match 'Codex\s+action needed\s+Not on PATH') $missingTools
} finally { $env:PATH = $savedPath }
$afterDoctor = Get-ChildItem -LiteralPath $snapshotPaths -File -Recurse -Force | Get-FileHash | Sort-Object -Property Path | ConvertTo-Json
Check 'doctor without -Fix leaves test home state unchanged' ($beforeDoctor -ceq $afterDoctor -and -not (Test-Path -LiteralPath "$staleLock.gate"))
Remove-Item -LiteralPath $staleLock
Check 'older crew config gets default dispatcher polls' ($cfg.dispatcherPollSeconds -eq 30 -and $cfg.dispatcherLimitedPollSeconds -eq 60)
$cfg.dispatcherPollSeconds = 1
$cfg.dispatcherLimitedPollSeconds = 1
Write-CrewFileAtomic -Path $configFile -Text ($cfg | ConvertTo-Json -Depth 6)
Remove-Item Env:OLLAMA_HOST

}

. Invoke-TestSection -SectionName 'live usage' -SectionBody {
. (Join-Path $crew 'crew-usage-refresh.ps1')
$sampleTime = [datetimeoffset]::Parse('2026-12-31T20:00:00Z').UtcDateTime
$sample = @{ num_turns = 0; total_cost_usd = 0; result = "Usage summary`nCurrent session: 33% used; resets Jan 1, 10am (Asia/Karachi)`nCurrent week (all models): 27% used`nOther models: 11% used" }
$parsed = ConvertFrom-ClaudeUsage $sample $sampleTime
Check 'Claude usage parses extra lines, missing minutes and year rollover in another zone' (
  $parsed.reading.fiveHour -eq 33 -and $parsed.reading.fiveHourResets -ceq '2027-01-01T05:00:00.0000000Z')
Check 'Claude usage keeps a window with no reset' ($parsed.reading.weekly -eq 27 -and -not $parsed.reading.weeklyResets)
$sample.total_cost_usd = 0.01
$paid = ConvertFrom-ClaudeUsage $sample $sampleTime
Check 'Claude refuses an answer that cost allowance' ($paid.pause -and -not $paid.reading)

$refreshScript = Join-Path $crew 'crew-usage-refresh.ps1'
$env:STUB_USAGE = 'good'
try {
  Set-CodexLimited -Until (Get-Date).AddHours(1) -Reason 'older marker'
  $null = & $refreshScript
  $liveCodex = Get-CodexUsage; $liveClaude = Get-ClaudeUsage
  Check 'Codex live usage ignores notifications and picks windows by duration' ($liveCodex.fiveHour -eq 39 -and $liveCodex.weekly -eq 26 -and $liveCodex.source -eq 'live')
  Check 'Claude live usage retries the rejected persistence flag' ($liveClaude.fiveHour -eq 33 -and $liveClaude.weekly -eq 27 -and $liveClaude.source -eq 'live')
  Check 'a newer below-limit live reading clears a Codex marker' (-not (Get-CodexLimitMarker))
  $liveText = [IO.File]::ReadAllText($script:CodexUsageFile)
  Write-CrewFileAtomic $script:CodexUsageFile (@{ fiveHour = 100; weekly = 40; reached = $true; source = 'live'; asOf = [datetime]::UtcNow.ToString('o')
    fiveHourResets = [datetime]::UtcNow.AddMinutes(-5).ToString('o'); weeklyResets = [datetime]::UtcNow.AddDays(3).ToString('o') } | ConvertTo-Json)
  Check 'a reached limit stops counting once its 5-hour window has reset' (-not (Get-CodexUsage).reached -and -not (Test-CodexLimited (Get-CodexUsage) (Read-CrewConfig)))
  Write-CrewFileAtomic $script:CodexUsageFile $liveText
  Save-ClaudeUsage 41 $null 27 $null 'desktop app'
  $manual = Get-ClaudeUsage
  $logEvent = ($usageText -split '\r?\n' | Where-Object { $_ -match '"used_percent"' } | Select-Object -Last 1) | ConvertFrom-Json -DateKind String
  $logEvent.timestamp = [datetime]::UtcNow.AddSeconds(1).ToString('o')
  [IO.File]::AppendAllText($usageLog, "`n$($logEvent | ConvertTo-Json -Compress -Depth 20)`n")
  Check 'newer Claude manual and Codex log readings beat live readings' ($manual.source -eq 'manual' -and $manual.fiveHour -eq 41 -and (Get-CodexUsage).source -eq 'log')

  $env:STUB_USAGE = 'offline'
  $null = & $refreshScript
  $failed = Read-CrewUsageFile $script:UsageRefreshFile
  $waitMinutes = ([datetime]$failed.codex.retryAt - [datetime]$failed.codex.at).TotalMinutes
  $null = & $refreshScript
  Check 'failure retains the live reading and enforces the first retry delay' (
    (Read-CrewUsageFile $script:CodexUsageFile).fiveHour -eq 39 -and (Read-CrewUsageFile $script:ClaudeUsageFile).fiveHour -eq 33 -and
    $failed.codex.error -match 'not signed in' -and $waitMinutes -eq 3 -and (Read-CrewUsageFile $script:UsageRefreshFile).codex.at -ceq $failed.codex.at)

  [IO.File]::Delete($script:UsageRefreshFile)
  $env:STUB_USAGE = 'paid'
  $null = & $refreshScript
  $paused = (Read-CrewUsageFile $script:UsageRefreshFile).claude
  Check 'a paid Claude response leaves the reading untouched and pauses for 24 hours' (
    (Read-CrewUsageFile $script:ClaudeUsageFile).fiveHour -eq 33 -and ([datetime]$paused.retryAt - [datetime]$paused.at).TotalHours -eq 24)
  [IO.File]::Delete($script:UsageRefreshFile)
  $usageLock = Enter-CrewLock -Name 'usage-refresh' -TimeoutMs 0
  try {
    $lockTimer = [Diagnostics.Stopwatch]::StartNew()
    $null = & $refreshScript
    Check 'a second usage refresh exits immediately without replacing state' (
      $lockTimer.ElapsedMilliseconds -lt 1000 -and (Test-CrewUsageRefreshing) -and -not (Test-Path -LiteralPath $script:UsageRefreshFile))
  } finally { Exit-CrewLock $usageLock }
} finally {
  Remove-Item Env:STUB_USAGE -ErrorAction SilentlyContinue
  [IO.File]::WriteAllText($usageLog, $usageText)
  foreach ($file in $script:UsageRefreshFile, $script:CodexUsageFile, $script:ClaudeUsageFile, $script:CodexLimitFile, (Join-Path $crew 'locks' 'usage-manual.json')) { [IO.File]::Delete($file) }
}
}

. Invoke-TestSection -SectionName 'usage' -SectionBody {
$now = [datetime]'2026-12-07T13:52:00'
$justPassed = [datetime]'2026-12-07T16:52:39'
Check 'retry time just passed gets a one-minute grace period' ((ConvertFrom-CodexRetryTime -Text 'try again at 4:52 PM' -Now $justPassed) -eq $justPassed.AddMinutes(1))
Check 'retry time later today stays today' ((ConvertFrom-CodexRetryTime -Text 'try again at 4:52 PM' -Now $now) -eq $now.AddHours(3))
Check 'retry time after midnight moves to tomorrow' ((ConvertFrom-CodexRetryTime -Text 'try again at 1:00 AM' -Now ([datetime]'2026-12-07T23:30:00')) -eq [datetime]'2026-12-08T01:00:00')
Check 'malformed retry time falls back to the usage reading' ($null -eq (ConvertFrom-CodexRetryTime -Text 'try again at 13:75 PM' -Now $now))
Check 'reset labels distinguish today, tomorrow, and later' ((Format-At -When $now.AddHours(3) -Now $now) -ceq '16:52 (in 3 h)' -and
  (Format-At -When $now.AddHours(16) -Now $now) -ceq 'tomorrow 05:52 (in 16 h)' -and
  (Format-At -When $now.AddDays(2).AddHours(3) -Now $now) -ceq 'Wed 16:52 (in 2 d)')
$u = pwsh -NoProfile -File (Join-Path $crew 'crew-usage.ps1') 2>&1 | Out-String
Check 'reads Codex usage from session log' ($u -match 'Codex\s+5 h 10%') $u
Check 'mode normal' ($u -match 'Mode:\s+normal') $u
$codexHome = $env:CODEX_HOME
$env:CODEX_HOME = Join-Path $env:HOME 'no-session-logs'
try {
  Set-CodexLimited -Until (Get-Date).Date.AddDays(1).AddHours(16) -Reason 'test marker without logs'
  $markerUsage = pwsh -NoProfile -File (Join-Path $crew 'crew-usage.ps1') | Out-String
  $markerStatus = '{}' | pwsh -NoProfile -File (Join-Path $crew 'crew-statusline.ps1') | Out-String
  $markerDoctor = pwsh -NoProfile -File $doctor | Out-String -Width 240
  Check 'usage without session logs shows the limit marker reason and day' ($markerUsage -match 'Codex limit marker: test marker without logs; until tomorrow 16:00 \(in \d+ h\)') $markerUsage
  Check 'status line shows the effective Codex reset' ($markerStatus -match 'codex-out until tomorrow 16:00 \(in \d+ h\)') $markerStatus
  Check 'doctor reports an active limit marker without clearing it' ((Test-Path -LiteralPath $script:CodexLimitFile) -and $markerDoctor -match 'test marker without logs; until tomorrow 16:00') $markerDoctor
} finally {
  $env:CODEX_HOME = $codexHome
  Remove-Item -LiteralPath $script:CodexLimitFile -ErrorAction SilentlyContinue
}

}

if ($IsWindows) {
  $stub = Join-Path (Split-Path $env:HOME) 'bin/node_modules/@openai/codex/bin/codex.js'
  $entryPoint = (Get-CodexLaunch).PrefixArgs | Select-Object -First 1
  if ($entryPoint -ne $stub) { throw 'Refusing to run jobs without the test Codex entry point.' }
}

. Invoke-TestSection -SectionName 'read job' -SectionBody {
. (Join-Path $crew 'crew-heartbeat-schedule.ps1')
$weekReset = [datetime]::UtcNow.AddDays(5.32).ToLocalTime()
Save-ClaudeUsage 10 ((Get-Date).AddHours(1)) 49 $weekReset 'test'
$pace = Get-CrewMode (Get-ClaudeUsage) (Get-CodexUsage) $cfg
Check 'Claude over weekly pace triggers saver below the absolute threshold' ($pace.mode -eq 'claude-saver' -and $pace.claudePace.overPace)
$usagePace = pwsh -NoProfile -File (Join-Path $crew 'crew-usage.ps1') | Out-String
$boardPace = pwsh -NoProfile -File (Join-Path $crew 'codex-jobs.ps1') | Out-String
Check 'usage and board show weekly pace' ($usagePace -match 'week 49% \(pace 24%\) over pace' -and $boardPace -match 'week 49% \(pace 24%\) over pace')
Save-ClaudeUsage 10 ((Get-Date).AddHours(1)) 49 ((Get-Date).AddDays(-1)) 'test'
Check 'expired weekly reading does not trigger saver' ((Get-CrewMode (Get-ClaudeUsage) (Get-CodexUsage) $cfg).mode -eq 'normal')
$rollout = Join-Path $day 'rollout-test.jsonl'
$originalLog = Get-Content -LiteralPath $rollout -Raw
$pacedLog = $originalLog | ConvertFrom-Json -DateKind String
$pacedLog.payload.rate_limits.secondary.used_percent = 49.0
$pacedLog.payload.rate_limits.secondary.resets_at = ([DateTimeOffset]$weekReset).ToUnixTimeSeconds()
$pacedLog | ConvertTo-Json -Depth 8 -Compress | Set-Content -LiteralPath $rollout
$pace = Get-CrewMode (Get-ClaudeUsage) (Get-CodexUsage) $cfg
Check 'Codex over weekly pace triggers saver below the absolute threshold' ($pace.mode -eq 'codex-saver' -and $pace.codexPace.overPace)
Set-Content -LiteralPath $rollout -Value $originalLog -NoNewline

$windowsSchedule = Get-CrewHeartbeatSchedule 'Windows' 'C:\Program Files\pwsh.exe' 'C:\Some Folder\crew-heartbeat.ps1'
Check 'Windows heartbeat builds one replaceable hidden ten-minute task' (($windowsSchedule.register -join ' ') -ceq '/Create /SC MINUTE /MO 10 /TN codex-crew-heartbeat /TR conhost.exe --headless "C:\Program Files\pwsh.exe" -NoProfile -WindowStyle Hidden -File "C:\Some Folder\crew-heartbeat.ps1" /F' -and ($windowsSchedule.remove -join ' ') -eq '/Delete /TN codex-crew-heartbeat /F')
$headless = Get-CrewHeadlessLaunch -Pwsh 'C:\Program Files\pwsh.exe' -ScriptPath 'C:\Some Folder\codex-task.ps1' -ScriptArgs @('-RunQueued', 'job-1')
Check 'Windows background launches go through conhost --headless' ($headless.FilePath -eq 'conhost.exe' -and $headless.CommandLine -ceq 'conhost.exe --headless "C:\Program Files\pwsh.exe" -NoProfile -File "C:\Some Folder\codex-task.ps1" -RunQueued job-1')
$macSchedule = Get-CrewHeartbeatSchedule 'macOS' '/opt/bin/pwsh' '/home/test/A & B/crew-heartbeat.ps1' $env:HOME '501'
$plist = [xml]$macSchedule.plist
Check 'macOS heartbeat builds a user LaunchAgent with escaped arguments and a 600-second interval' ($plist.plist.dict.integer -eq '600' -and $plist.plist.dict.array.string[-1] -eq '/home/test/A & B/crew-heartbeat.ps1' -and $macSchedule.register[1] -eq 'gui/501' -and $macSchedule.remove[1] -eq 'gui/501/com.codex-crew.heartbeat' -and $macSchedule.path -like '*com.codex-crew.heartbeat.plist')
$linuxSchedule = Get-CrewHeartbeatSchedule 'Linux' '/opt/bin/pwsh' '/home/test/A 100%/crew-heartbeat.ps1'
Check 'Linux heartbeat quotes the command and tags the ten-minute entry' ($linuxSchedule.line -ceq "*/10 * * * * '/opt/bin/pwsh' -NoProfile -File '/home/test/A 100\%/crew-heartbeat.ps1' # codex-crew-heartbeat")

$work = Join-Path $env:HOME 'work'; New-Item -ItemType Directory -Force $work | Out-Null
'Summarise the folder.' | Set-Content (Join-Path $env:HOME 'brief.md')
$r = pwsh -NoProfile -File $cli run -Name 'read test' -Repo $work -Mode read -Tier bulk -BriefFile (Join-Path $env:HOME 'brief.md') -Session t 2>&1 | Out-String
Check 'crew run forwards arguments and completes the stub read job' ($r -match 'DONE' -and $LASTEXITCODE -eq 0) $r
Check 'tokens parsed' ($r -match 'tokens: 1234') $r
$readJob = Read-CrewJobs | Where-Object { $_.name -eq 'read test' }
Check 'default job records the tier timeout in minutes and seconds' ($readJob.timeoutMin -eq 10 -and $readJob.timeoutSec -eq 600)

}

. Invoke-TestSection -SectionName 'write job in a git worktree' -SectionBody {
$repo = Join-Path $env:HOME 'repo'; New-Item -ItemType Directory -Force $repo | Out-Null
'print(1)' | Set-Content (Join-Path $repo 'a.py'); git -C $repo init -q -b main; git -C $repo add -A; git -C $repo commit -q -m init
$w = pwsh -NoProfile -File $task -Name 'write test' -Repo $repo -Mode write -Tier standard -BriefFile (Join-Path $env:HOME 'brief.md') -Session t 2>&1 | Out-String
Check 'write job done' ($w -match 'DONE') $w
Check 'worktree created' ((git -C $repo worktree list | Measure-Object).Count -ge 2)

}

. Invoke-TestSection -SectionName 'output guards' -SectionBody {
$guardRepo = Join-Path $env:HOME 'guard-repo'
New-Item -ItemType Directory -Path $guardRepo | Out-Null
Set-Content -LiteralPath (Join-Path $guardRepo 'a.py') -Value 'print(1)' -Encoding utf8NoBOM
Set-Content -LiteralPath (Join-Path $guardRepo 'keep.txt') -Value 'original' -Encoding utf8BOM
$bigBytes = [Text.Encoding]::UTF8.GetBytes("caf`u{E9}`n`u{1F642}`r`n" * 7000)
[IO.File]::WriteAllBytes((Join-Path $guardRepo 'big.txt'), $bigBytes)
[IO.File]::WriteAllBytes((Join-Path $guardRepo 'binary.dat'), [byte[]](0x80, 0xFF, 0x41))
[IO.File]::WriteAllText((Join-Path $guardRepo 'unicode.txt'), "· → é`n")
[IO.File]::WriteAllText((Join-Path $guardRepo 'sections.md'), "# Keep`nfirst`n## Remove`nsecond`nthird`n")
[IO.File]::WriteAllText((Join-Path $guardRepo 'large-edit.txt'), ('x' * 25KB))
[IO.File]::WriteAllText((Join-Path $guardRepo 'small-edit.txt'), ('x' * 5KB))
New-Item -ItemType Directory -Path (Join-Path $guardRepo 'app') | Out-Null
Set-Content -LiteralPath (Join-Path $guardRepo 'app/placeholder.txt') -Value 'placeholder'
Set-Content -LiteralPath (Join-Path $guardRepo '.gitignore') -Value 'old.log'
git -C $guardRepo init -q -b main; git -C $guardRepo config core.autocrlf false
git -C $guardRepo add -A; git -C $guardRepo commit -q -m init
$guardArgs = @{ Repo = $guardRepo; Tier = 'standard'; BriefFile = (Join-Path $env:HOME 'brief.md'); NoLocal = $true }
$env:STUB_SLEEP = '0.01'
try {
  $env:STUB_WRITE_BOM = 'a.py'; $env:STUB_EXTRA = 'extra.py'
  $report = & $task @guardArgs -Mode write -Name 'guard worktree' -AllowedFiles 'a.py' 2>&1 | Out-String
  Check 'guarded worktree job exits 0' ($LASTEXITCODE -eq 0) $report
  $guardJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard worktree' }
  $expected = [Convert]::ToHexString([Text.Encoding]::UTF8.GetBytes("print(2)`n"))
  Check 'worktree BOM stripped without changing other bytes' ([Convert]::ToHexString([IO.File]::ReadAllBytes((Join-Path $guardJob.worktree 'a.py'))) -ceq $expected)
  $hasGuardPatch = $guardJob.patch -and (Test-Path -LiteralPath $guardJob.patch -PathType Leaf)
  Check 'guarded worktree patch exists' $hasGuardPatch
  $guardPatch = if ($hasGuardPatch) { Get-Content -LiteralPath $guardJob.patch -Raw }
  Check 'guarded worktree patch includes the allowed file' ($guardPatch -match 'a\.py') $guardPatch
  Check 'extra file discarded from worktree and patch' ($hasGuardPatch -and -not (Test-Path -LiteralPath (Join-Path $guardJob.worktree 'extra.py')) -and $guardPatch -notmatch 'extra\.py' -and $guardPatch -notmatch '\uFEFF') $guardPatch
  Check 'guarded worktree metadata lists each output' ($guardJob.filesChanged.Count -eq 1 -and $guardJob.filesChanged[0] -ceq 'a.py' -and $guardJob.bomStripped.Count -eq 1 -and $guardJob.bomStripped[0] -ceq 'a.py' -and $guardJob.outOfScope.Count -eq 1 -and $guardJob.outOfScope[0] -ceq 'extra.py')
  Check 'guarded worktree report lists both actions' ($report -match '(?m)^Out of scope, discarded: extra\.py\r?$' -and $report -match '(?m)^BOM stripped: a\.py\r?$') $report
  Check 'secret rules ignore code that reads a token but catch quoted and .env literals' (
    @(Get-CrewSecretMatch -Text 'token = get_token()').Count -eq 0 -and
    @(Get-CrewSecretMatch -Text 'password = request.form["password"]').Count -eq 0 -and
    (Get-CrewSecretMatch -Text 'password = "hunter22x"').rule -ceq 'generic-secret' -and
    (Get-CrewSecretMatch -Text 'DB_PASSWORD=hunter22x' -CheckEntropy).rule -ceq 'generic-env-secret')
  Check 'clean patch records an empty secret array and shows the apply command' ($guardJob.blockedSecrets -is [array] -and $guardJob.blockedSecrets.Count -eq 0 -and $report -match '(?m)^Apply after review:') $report

  Remove-Item -LiteralPath Env:STUB_WRITE_BOM, Env:STUB_EXTRA
  foreach ($mode in 'write', 'write-inplace') {
    $env:STUB_SECRET = if ($mode -eq 'write') { 'sample.env' } else { 'secret sample.txt' }
    if ($mode -eq 'write-inplace') {
      Set-Content -LiteralPath (Join-Path $guardRepo $env:STUB_SECRET) -Value 'pre-existing untracked file' -Encoding utf8NoBOM
    }
    $name = "guard secret $mode"
    $report = & $task @guardArgs -Mode $mode -Name $name 2>&1 | Out-String
    $secretExit = $LASTEXITCODE
    $secretJob = Read-CrewJobs | Where-Object { $_.name -eq $name }
    $secretJson = Get-Content -LiteralPath (Join-Path $secretJob.dir 'job.json') -Raw
    $firstFinding = $secretJob.blockedSecrets[0]
    Check "$mode secret scan keeps worker success and records a masked finding" ($secretExit -eq 0 -and $secretJob.status -eq 'done' -and $firstFinding.file -ceq $env:STUB_SECRET -and $firstFinding.line -eq 1 -and $firstFinding.rule -ceq 'openai-key' -and $firstFinding.preview -ceq 'sk-p****')
    $location = [regex]::Escape($env:STUB_SECRET)
    Check "$mode report blocks apply and prints only masked findings" ($report -match '(?m)^Secrets found, patch blocked:' -and $report -match "${location}:1 openai-key \(sk-p\*{4}\)" -and $report -notmatch 'Apply after review:' -and ($report + $secretJson) -notmatch 'Q9k2X7c4|G7uQk6N9')
    if ($mode -eq 'write') {
      $entropy = $secretJob.blockedSecrets[1]
      Check 'dotenv entropy finding points to line 2 and keeps the blocked patch' ($entropy.line -eq 2 -and $entropy.rule -ceq 'high-entropy' -and $entropy.preview -ceq 'G7uQ****' -and (Test-Path -LiteralPath $secretJob.patch -PathType Leaf))
    } else {
      Check 'entropy is not scanned in ordinary files' ($secretJob.blockedSecrets.Count -eq 1)
    }
  }
  Remove-Item -LiteralPath (Join-Path $guardRepo $env:STUB_SECRET)
  Remove-Item -LiteralPath Env:STUB_SECRET

  $env:STUB_WRITE_BOM = 'keep.txt'
  $report = & $task @guardArgs -Mode write -Name 'guard existing BOM' 2>&1 | Out-String
  $kept = Read-CrewJobs | Where-Object { $_.name -eq 'guard existing BOM' }
  Check 'committed BOM is kept without an allowlist' ($LASTEXITCODE -eq 0 -and $kept.allowedFiles.Count -eq 0 -and $kept.bomStripped.Count -eq 0 -and [Convert]::ToHexString([IO.File]::ReadAllBytes((Join-Path $kept.worktree 'keep.txt'))) -ceq "EFBBBF$expected") $report

  Remove-Item -LiteralPath Env:STUB_WRITE_BOM
  $env:STUB_BOM_FROM = 'big.txt'
  $report = & $task @guardArgs -Mode write -Name 'guard large UTF-8' 2>&1 | Out-String
  $largeJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard large UTF-8' }
  Check 'large mixed-ending UTF-8 is preserved byte for byte' ($LASTEXITCODE -eq 0 -and ($largeJob.bomStripped -join ',') -ceq 'big.txt' -and [Convert]::ToHexString([IO.File]::ReadAllBytes((Join-Path $largeJob.worktree 'big.txt'))) -ceq [Convert]::ToHexString($bigBytes)) $report

  $env:STUB_BOM_FROM = 'binary.dat'
  $report = & $task @guardArgs -Mode write -Name 'guard invalid UTF-8' 2>&1 | Out-String
  $binaryJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard invalid UTF-8' }
  Check 'invalid UTF-8 is left untouched' ($LASTEXITCODE -eq 0 -and $binaryJob.bomStripped.Count -eq 0 -and [Convert]::ToHexString([IO.File]::ReadAllBytes((Join-Path $binaryJob.worktree 'binary.dat'))) -ceq 'EFBBBF80FF41') $report

  Remove-Item -LiteralPath Env:STUB_BOM_FROM
  $env:STUB_MOJIBAKE = 'unicode.txt'
  $report = & $task @guardArgs -Mode write -Name 'guard mojibake' -AllowedFiles 'unicode.txt' 2>&1 | Out-String
  $encodingExit = $LASTEXITCODE
  $encodingJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard mojibake' }
  Check 'mojibake is restored from HEAD and reported' ($encodingExit -eq 0 -and $encodingJob.encodingBroken -ccontains 'unicode.txt' -and -not $encodingJob.patch -and [IO.File]::ReadAllText((Join-Path $encodingJob.worktree 'unicode.txt')) -ceq "· → é`n" -and $report -match '(?m)^Encoding broken, restored: unicode\.txt') $report
  Remove-Item -LiteralPath Env:STUB_MOJIBAKE

  $dirtyUnicode = Join-Path $guardRepo 'unicode.txt'
  [IO.File]::WriteAllText($dirtyUnicode, "dirty · → é`r`n")
  $env:STUB_INVALID_UTF8 = 'unicode.txt'
  $report = & $task @guardArgs -Mode write-inplace -Name 'guard dirty encoding' -AllowedFiles 'unicode.txt' 2>&1 | Out-String
  $encodingExit = $LASTEXITCODE
  $encodingJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard dirty encoding' }
  Check 'invalid UTF-8 restores dirty pre-job bytes' ($encodingExit -eq 0 -and $encodingJob.encodingBroken -ccontains 'unicode.txt' -and [IO.File]::ReadAllText($dirtyUnicode) -ceq "dirty · → é`r`n") $report
  Remove-Item -LiteralPath Env:STUB_INVALID_UTF8
  [IO.File]::WriteAllText($dirtyUnicode, "· → é`n")

  $env:STUB_DELETE_LINES = 'sections.md'
  $report = & $task @guardArgs -Mode write -Name 'guard deletion' -AllowedFiles 'sections.md' 2>&1 | Out-String
  $deleteExit = $LASTEXITCODE
  $deleteJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard deletion' }
  $deletion = $deleteJob.largeDeletes | Select-Object -First 1
  Check 'large Markdown deletion is reported and kept' ($deleteExit -eq 0 -and $deletion.file -ceq 'sections.md' -and $deletion.deletedPct -eq 80 -and $deletion.headingsRemoved -ccontains '## Remove' -and $deleteJob.patch -and [IO.File]::ReadAllText((Join-Path $deleteJob.worktree 'sections.md')) -ceq "# Keep`n" -and $report -match '(?m)^Large deletions \(review before applying\): sections\.md') $report
  $report = & $task @guardArgs -Mode write -Name 'guard allowed deletion' -AllowedFiles 'sections.md' -AllowLargeDeletes 2>&1 | Out-String
  $deleteExit = $LASTEXITCODE
  $deleteJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard allowed deletion' }
  Check 'AllowLargeDeletes suppresses the warning and keeps the patch' ($deleteExit -eq 0 -and $deleteJob.allowLargeDeletes -and -not $deleteJob.largeDeletes.Count -and $deleteJob.patch -and $report -notmatch 'Large deletions') $report
  Remove-Item -LiteralPath Env:STUB_DELETE_LINES

  $env:STUB_WRITE_BOM = 'app/[id].tsx'
  $report = & $task @guardArgs -Mode write -Name 'guard literal brackets' -AllowedFiles 'app/[id].tsx' 2>&1 | Out-String
  $bracketJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard literal brackets' }
  Check 'allowlist matches literal brackets' ($LASTEXITCODE -eq 0 -and $bracketJob.outOfScope.Count -eq 0 -and ($bracketJob.filesChanged -join ',') -ceq 'app/[id].tsx' -and (Test-Path -LiteralPath (Join-Path $bracketJob.worktree 'app/[id].tsx'))) $report

  $env:STUB_WRITE_BOM = 'a.py'; $env:STUB_EXTRA = 'extra.py'
  $dirtyFile = Join-Path $guardRepo 'before.txt'
  Set-Content -LiteralPath $dirtyFile -Value 'pre-existing' -NoNewline
  $report = & $task @guardArgs -Mode write-inplace -Name 'guard in-place' -AllowedFiles 'a.py' 2>&1 | Out-String
  Check 'in-place BOM stripped without changing other bytes' ($LASTEXITCODE -eq 0 -and [Convert]::ToHexString([IO.File]::ReadAllBytes((Join-Path $guardRepo 'a.py'))) -ceq $expected) $report
  Check 'in-place guard removes only the new out-of-scope file' (-not (Test-Path -LiteralPath (Join-Path $guardRepo 'extra.py')) -and (Get-Content -LiteralPath $dirtyFile -Raw) -ceq 'pre-existing' -and $report -match '(?m)^Out of scope, left in place \(not created by this job or dirty before it\): before\.txt\r?$') $report

  $env:STUB_WRITE_BOM = 'keep.txt'
  $env:STUB_EXTRA = 'a.py'
  $dirtyText = Join-Path $guardRepo 'keep.txt'
  Set-Content -LiteralPath $dirtyText -Value 'dirty without BOM' -Encoding utf8NoBOM
  $original = git -C $guardRepo show HEAD:a.py
  Set-Content -LiteralPath (Join-Path $guardRepo 'a.py') -Value $original -Encoding utf8NoBOM
  $report = & $task @guardArgs -Mode write-inplace -Name 'guard dirty BOM' -AllowedFiles 'KEEP.*' 2>&1 | Out-String
  Check 'dirty file BOM compared with its pre-job bytes, not HEAD' ($LASTEXITCODE -eq 0 -and [Convert]::ToHexString([IO.File]::ReadAllBytes($dirtyText)) -ceq $expected) $report
  Check 'out-of-scope tracked file restored from HEAD' ((Get-Content -LiteralPath (Join-Path $guardRepo 'a.py')) -ceq $original -and $report -match '(?m)^Out of scope, discarded: a\.py\r?$') $report

  Remove-Item -LiteralPath Env:STUB_WRITE_BOM, Env:STUB_EXTRA
  $oldLog = Join-Path $guardRepo 'old.log'
  Set-Content -LiteralPath $oldLog -Value 'pre-existing' -NoNewline
  [IO.File]::SetCreationTimeUtc($oldLog, [DateTime]::UtcNow.AddHours(-1))
  if ([IO.File]::GetCreationTimeUtc($oldLog) -gt [DateTime]::UtcNow.AddSeconds(-2)) { Start-Sleep -Seconds 3 }
  $env:STUB_FORCE_ADD = 'old.log'
  $report = & $task @guardArgs -Mode write-inplace -Name 'guard pre-existing ignored file' -AllowedFiles 'a.py' 2>&1 | Out-String
  $ignoredJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard pre-existing ignored file' }
  Check 'pre-existing ignored file survives force-add and is reported' ($LASTEXITCODE -eq 0 -and $ignoredJob.outOfScope -ccontains 'old.log' -and (Test-Path -LiteralPath $oldLog) -and (Get-Content -LiteralPath $oldLog -Raw) -ceq 'pre-existing' -and $report -match '(?m)^Out of scope, left in place .*\bold\.log\b') $report
  $stagedOldLog = git -C $guardRepo diff --cached --name-only -- old.log
  Check 'pre-existing ignored file is unstaged' ($LASTEXITCODE -eq 0 -and -not $stagedOldLog)
  Remove-Item -LiteralPath Env:STUB_FORCE_ADD

  if ($IsWindows) {
    $lockedFile = Join-Path $guardRepo 'locked.txt'
    Set-Content -LiteralPath $lockedFile -Value 'pre-existing' -NoNewline -Encoding utf8BOM
    $lock = [IO.File]::Open($lockedFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
      $report = & $task @guardArgs -Mode write-inplace -Name 'guard locked prefix' -AllowedFiles 'locked.txt' 2>&1 | Out-String
      $lockedJob = Read-CrewJobs | Where-Object { $_.name -eq 'guard locked prefix' }
      Check 'unreadable pre-job prefix does not abort the job or strip the BOM' ($LASTEXITCODE -eq 0 -and $lockedJob.status -eq 'done' -and $lockedJob.bomStripped.Count -eq 0) $report
    } finally { $lock.Dispose() }
  }

  $profileFile = Join-Path $guardRepo '.crew.json'
  @{
    test = 'pytest'; lint = 'ruff check .'; typecheck = 'mypy .'; build = 'python -m build'
    notes = 'Keep fixtures small.'; allowedPaths = @(' a.py ', 'app\*', '*.lock'); forbiddenPaths = @('*.lock')
  } | ConvertTo-Json | Set-Content -LiteralPath $profileFile -Encoding utf8NoBOM
  $env:STUB_WRITE_BOM = 'keep.txt'; $env:STUB_EXTRA = 'blocked.lock'
  $report = & $task @guardArgs -Mode write -Name 'profile guards' 2>&1 | Out-String
  $profileExit = $LASTEXITCODE
  $profileJob = Read-CrewJobs | Where-Object { $_.name -eq 'profile guards' }
  Check 'profile allowlist discards a tracked change when AllowedFiles is absent' ($profileExit -eq 0 -and $profileJob.profile -eq $true -and ($profileJob.allowedFiles -join ',') -ceq 'a.py,app/*,*.lock' -and ($profileJob.outOfScope -join ',') -ceq 'keep.txt' -and (Get-Content -LiteralPath (Join-Path $profileJob.worktree 'keep.txt')) -ceq 'original') $report
  Check 'forbidden pattern wins over the profile allowlist' (($profileJob.forbidden -join ',') -ceq 'blocked.lock' -and -not (Test-Path -LiteralPath (Join-Path $profileJob.worktree 'blocked.lock')) -and -not $profileJob.patch -and $report -match '(?m)^Forbidden by \.crew\.json, discarded: blocked\.lock\r?$') $report

  $env:STUB_WRITE_BOM = 'accepted.txt'
  $report = & $task @guardArgs -Mode write-inplace -Name 'profile explicit allowlist' -AllowedFiles 'accepted.txt,*.lock' 2>&1 | Out-String
  $explicitExit = $LASTEXITCODE
  $explicitJob = Read-CrewJobs | Where-Object { $_.name -eq 'profile explicit allowlist' }
  Check 'explicit allowlist replaces the profile default but not forbidden paths' ($explicitExit -eq 0 -and ($explicitJob.allowedFiles -join ',') -ceq 'accepted.txt,*.lock' -and ($explicitJob.filesChanged -join ',') -ceq 'accepted.txt' -and ($explicitJob.forbidden -join ',') -ceq 'blocked.lock' -and -not (Test-Path -LiteralPath (Join-Path $guardRepo 'blocked.lock'))) $report

  Remove-Item -LiteralPath Env:STUB_WRITE_BOM, Env:STUB_EXTRA
  $readArgs = $guardArgs.Clone()
  $readArgs.Repo = Join-Path $guardRepo 'app'
  $report = & $task @readArgs -Mode read -Name 'profile prompt' 2>&1 | Out-String
  $profileExit = $LASTEXITCODE
  $readJob = Read-CrewJobs | Where-Object { $_.name -eq 'profile prompt' }
  $prompt = Get-Content -LiteralPath (Join-Path $readJob.dir 'prompt.md') -Raw
  Check 'read job appends profile commands and notes from the git root' ($profileExit -eq 0 -and $readJob.profile -eq $true -and $prompt -match '(?s)# Brief.*## Project profile.*Run these to verify:.*test: pytest.*lint: ruff check \..*typecheck: mypy \..*build: python -m build.*Notes: Keep fixtures small\.') $prompt
  Check 'job without a profile records false' ($guardJob.profile -eq $false)

  Set-CodexLimited (Get-Date).AddMinutes(5) 'test output guards'
  try {
    $report = & $task @guardArgs -Mode write -Name 'guard queued' -Queue 2>&1 | Out-String
    $queueExit = $LASTEXITCODE
    $guardQueue = Read-CrewJobs | Where-Object { $_.name -eq 'guard queued' }
    Check 'queued job saves the normalised profile allowlist' ($queueExit -eq 6 -and $guardQueue.status -eq 'queued' -and $guardQueue.profile -eq $true -and ($guardQueue.allowedFiles -join ',') -ceq 'a.py,app/*,*.lock') $report
    if ($guardQueue) { Remove-Item -LiteralPath (Join-Path $guardQueue.dir 'job.json') }
  } finally { Remove-Item -LiteralPath (Join-Path $crew 'codex-limited.json') }

  Set-Content -LiteralPath $profileFile -Value '{ invalid' -Encoding utf8NoBOM
  $report = & $task @readArgs -Mode read -Name 'invalid profile' 2>&1 | Out-String
  Check 'invalid .crew.json exits 4 with a clear message' ($LASTEXITCODE -eq 4 -and $report -match 'Invalid \.crew\.json') $report
} finally {
  Remove-Item -LiteralPath Env:STUB_WRITE_BOM, Env:STUB_EXTRA, Env:STUB_BOM_FROM, Env:STUB_FORCE_ADD, Env:STUB_SECRET, Env:STUB_SLEEP, Env:STUB_MOJIBAKE, Env:STUB_INVALID_UTF8, Env:STUB_DELETE_LINES -ErrorAction SilentlyContinue
}

}

. Invoke-TestSection -SectionName 'project profile init' -SectionBody {
$nodeRepo = Join-Path $env:HOME 'node-repo'
$pythonRepo = Join-Path $env:HOME 'python-repo'
$nodeSubdir = Join-Path $nodeRepo 'src'
$null = [IO.Directory]::CreateDirectory($nodeSubdir)
$null = [IO.Directory]::CreateDirectory($pythonRepo)
git -C $nodeRepo init -q
git -C $pythonRepo init -q
Set-Content -LiteralPath (Join-Path $nodeRepo 'package.json') -Value '{"scripts":{"test":"vitest","lint":"eslint .","build":"vite build"}}' -Encoding utf8NoBOM
Set-Content -LiteralPath (Join-Path $nodeRepo 'tsconfig.json') -Value '{}' -Encoding utf8NoBOM
Set-Content -LiteralPath (Join-Path $pythonRepo 'pyproject.toml') -Value @('[tool.pytest.ini_options]', '[tool.ruff.lint]', '[tool.mypy]') -Encoding utf8NoBOM
$nodeProfileFile = Join-Path $nodeRepo '.crew.json'
$report = & $cli init -Path $nodeSubdir 2>&1 | Out-String
$initExit = $LASTEXITCODE
$nodeProfile = if (Test-Path -LiteralPath $nodeProfileFile) { Get-Content -LiteralPath $nodeProfileFile -Raw | ConvertFrom-Json }
Check 'crew init detects Node and writes the profile at the git root' ($initExit -eq 0 -and $report -match 'Detected: Node\.js' -and $nodeProfile.test -ceq 'npm test' -and $nodeProfile.lint -ceq 'npm run lint' -and $nodeProfile.typecheck -ceq 'tsc --noEmit' -and $nodeProfile.build -ceq 'npm run build') $report
Check 'crew init adds default forbidden paths and placeholder notes' (($nodeProfile.forbiddenPaths -join ',') -ceq '.git/*,.env,.env.*,**/*.pem' -and $nodeProfile.notes)

Set-Content -LiteralPath $nodeProfileFile -Value '{"notes":"keep me"}' -Encoding utf8NoBOM
$report = & $cli init -Path $nodeRepo 2>&1 | Out-String
Check 'crew init refuses to overwrite without Force' ($LASTEXITCODE -eq 4 -and $report -match 'already exists' -and (Get-Content -LiteralPath $nodeProfileFile) -ceq '{"notes":"keep me"}') $report
$report = & $cli init -Path $nodeRepo -Force 2>&1 | Out-String
Check 'crew init overwrites with Force' ($LASTEXITCODE -eq 0 -and (Get-Content -LiteralPath $nodeProfileFile -Raw | ConvertFrom-Json).test -ceq 'npm test') $report

$report = & $cli init -Path $pythonRepo 2>&1 | Out-String
$initExit = $LASTEXITCODE
$pythonProfileFile = Join-Path $pythonRepo '.crew.json'
$pythonProfile = if (Test-Path -LiteralPath $pythonProfileFile) { Get-Content -LiteralPath $pythonProfileFile -Raw | ConvertFrom-Json }
Check 'crew init detects Python and configured checks' ($initExit -eq 0 -and $report -match 'Detected: Python' -and $pythonProfile.test -ceq 'pytest' -and $pythonProfile.lint -ceq 'ruff check .' -and $pythonProfile.typecheck -ceq 'mypy .' -and -not $pythonProfile.build) $report
}

. Invoke-TestSection -SectionName 'local telemetry' -SectionBody {
$telemetryDir = Join-Path $crew 'telemetry'
Check 'environment override disables telemetry' (-not (Test-Path -LiteralPath $telemetryDir))
$telemetryConfig = Get-Content -LiteralPath $configFile -Raw
$cfg.telemetry.endpoints = @("$ollamaUrl/sample?endpoint=private")
$cfg.telemetry.bandwidthUrl = "$ollamaUrl/sample?bandwidth=private"
$cfg.telemetry.probeTimeoutSec = 1
$cfg.telemetry.enabled = $false
Write-CrewFileAtomic -Path $configFile -Text ($cfg | ConvertTo-Json -Depth 6)
$env:CREW_TELEMETRY = '1'
$marker = 'unique-telemetry-private-brief-43'
$telemetryBrief = Join-Path $env:HOME 'telemetry-brief.md'
"Update the readme. $marker" | Set-Content -LiteralPath $telemetryBrief -Encoding utf8NoBOM

function Read-TestTelemetry([string]$Stream, [string]$Directory = $telemetryDir) {
  Get-ChildItem -LiteralPath $Directory -Filter "$Stream-*.jsonl" -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
    $path = $_.FullName
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
      try { $lines = Get-Content -LiteralPath $path -ErrorAction Stop; break }
      catch [IO.IOException] { if ($attempt -eq 2) { throw }; Start-Sleep -Milliseconds 25 }
    }
    $lines | ForEach-Object { try { $_ | ConvertFrom-Json -ErrorAction Stop } catch { } }
  }
}

$server = Start-TestOllama
try {
  Write-CrewSystemSnapshot -Reason heartbeat
  Write-CrewNetworkSnapshot -Reason heartbeat
  Write-CrewEvent -JobId 'disabled' -Type 'job.requested'
  Check 'enabled false disables all telemetry streams' (-not (Test-Path -LiteralPath $telemetryDir))
  Check 'missing telemetry config is safe under strict mode' (& { Set-StrictMode -Version Latest; Test-CrewTelemetry ([pscustomobject]@{}) })
  $cfg.telemetry.enabled = $true
  Write-CrewFileAtomic -Path $configFile -Text ($cfg | ConvertTo-Json -Depth 6)
  $out = pwsh -NoProfile -File $task -Name 'telemetry Codex' -Repo $work -Mode read -Tier bulk -NoLocal -BriefFile $telemetryBrief 2>&1 | Out-String
  Check 'telemetry Codex stub succeeds' ($LASTEXITCODE -eq 0) $out
  $inferred = Read-CrewJobs | Where-Object name -eq 'telemetry Codex'
  $out = pwsh -NoProfile -File $task -Name 'telemetry local' -Repo $work -Mode read -Tier local -Category research -BriefFile $telemetryBrief 2>&1 | Out-String
  Check 'telemetry local stub succeeds' ($LASTEXITCODE -eq 0) $out
  $explicit = Read-CrewJobs | Where-Object name -eq 'telemetry local'
  $env:STUB_WRITE_BOM = 'telemetry-allowed.py'; $env:STUB_EXTRA = 'telemetry-extra.py'
  try {
    $out = pwsh -NoProfile -File $task -Name 'telemetry guarded' -Repo $repo -Mode write -Tier standard -NoLocal -BriefFile $telemetryBrief -AllowedFiles $env:STUB_WRITE_BOM 2>&1 | Out-String
    Check 'telemetry guarded stub succeeds' ($LASTEXITCODE -eq 0) $out
  } finally { Remove-Item -LiteralPath Env:STUB_WRITE_BOM, Env:STUB_EXTRA }
  $guarded = Read-CrewJobs | Where-Object name -eq 'telemetry guarded'
  $events = @(Read-TestTelemetry 'events')
  $codexEvents = @($events | Where-Object jobId -eq $inferred.id)
  $ended = $codexEvents | Where-Object type -eq 'job.ended'
  $endKeys = 'status', 'totalMs', 'queueWaitMs', 'provider', 'model', 'tier', 'mode', 'category', 'routingReason', 'fallbackFrom', 'attempts', 'exitCode', 'tokens', 'tokensPerSec', 'filesChanged', 'linesAdded', 'linesRemoved', 'patchBytes', 'outOfScope', 'bomStripped'
  $missing = @($endKeys | Where-Object { $_ -notin $ended.PSObject.Properties.Name })
  Check 'Codex job emits lifecycle and required end fields' ($codexEvents.Count -gt 0 -and $codexEvents[0].type -eq 'job.requested' -and 'job.started' -in $codexEvents.type -and $ended.status -eq 'done' -and $missing.Count -eq 0) ($missing -join ', ')
  $guardedEnd = $events | Where-Object { $_.jobId -eq $guarded.id -and $_.type -eq 'job.ended' }
  Check 'end events contain numeric guard counts' ($guardedEnd.outOfScope -is [long] -and $guardedEnd.outOfScope -eq 1 -and $guardedEnd.bomStripped -is [long] -and $guardedEnd.bomStripped -eq 1 -and $ended.outOfScope -is [long] -and $ended.outOfScope -eq 0 -and $ended.bomStripped -is [long] -and $ended.bomStripped -eq 0)
  $guardPhase = @($events | Where-Object { $_.jobId -eq $guarded.id -and $_.type -eq 'phase.end' -and $_.name -eq 'guard_check' })
  Check 'write job records the guard_check phase once' ($guardPhase.Count -eq 1 -and $guardPhase[0].durationMs -is [long] -and $guarded.telemetry.phases.guard_check -eq $guardPhase[0].durationMs)
  if ($guarded) { pwsh -NoProfile -File (Join-Path $crew 'codex-jobs.ps1') -Clean $guarded.id | Out-Null }
  $phases = @($codexEvents | Where-Object type -eq 'phase.end')
  Check 'phases reflect the read path and job.json timings' (($phases.name -join ',') -eq 'lock_wait,routing,prompt_build,worker_run,collect' -and $inferred.telemetry.phases.worker_run -eq ($phases | Where-Object name -eq 'worker_run').durationMs -and $inferred.telemetry.totalMs -gt 0 -and $inferred.telemetry.queueWaitMs -eq 0)
  $requested = $codexEvents | Where-Object type -eq 'job.requested'
  Check 'category is inferred from brief and saved' ($requested.category -eq 'docs' -and $requested.categoryInferred -and $inferred.category -eq 'docs' -and $inferred.categoryInferred)
  Check 'explicit category overrides brief and sets flag false' ($explicit.category -eq 'research' -and $explicit.categoryInferred -eq $false -and (Get-CrewCategory 'test docs' 'review') -eq 'review' -and (Get-CrewCategory 'test docs' 'read') -eq 'tests')
  $localEnd = $events | Where-Object { $_.jobId -eq $explicit.id -and $_.type -eq 'job.ended' }
  Check 'local end event records Ollama sizes before and after' ($localEnd.ollamaPsBefore -and $localEnd.ollamaPsAfter -and $localEnd.ollamaPsBefore[0].sizeMB -eq 2 -and $localEnd.ollamaPsAfter[0].vramMB -eq 1)
  Check 'Ollama names are limited to configured model and base model names' (($localEnd.ollamaPsAfter.name -join ',') -ceq 'crew-qwen3.5-4b:latest,qwen3.5:4b,other')
  $timer = [Diagnostics.Stopwatch]::StartNew()
  do {
    $systems = @(Read-TestTelemetry 'system')
    $network = @(Read-TestTelemetry 'network')
    $pending = @(foreach ($snapshotJob in $inferred, $explicit, $guarded) { foreach ($reason in 'job_start', 'job_end') {
      if (-not ($systems | Where-Object { $_.jobId -eq $snapshotJob.id -and $_.reason -eq $reason })) { $reason }
    } })
    if (-not $pending.Count -and $network.Count -ge 2) { break }
    Start-Sleep -Milliseconds 200
  } while ($timer.Elapsed.TotalSeconds -lt 30)
  foreach ($snapshotJob in $inferred, $explicit, $guarded) {
    $start = $systems | Where-Object { $_.jobId -eq $snapshotJob.id -and $_.reason -eq 'job_start' }
    $end = $systems | Where-Object { $_.jobId -eq $snapshotJob.id -and $_.reason -eq 'job_end' }
    Check 'background start and end system snapshots arrive with Unix ms' ($start.ts -is [long] -and $start.ollama.up -and $end.ts -is [long]) $snapshotJob.name
  }
  $codexStart = $network | Where-Object jobId -eq $inferred.id
  Check 'only Codex probes network at start, without bandwidth' ($network.Count -eq 2 -and $guarded.id -in $network.jobId -and $explicit.id -notin $network.jobId -and $codexStart.reason -eq 'codex_start' -and 'bandwidth' -notin $codexStart.PSObject.Properties.Name -and $codexStart.endpoints[0].ok)

  if ($IsWindows) {
    $spacedCrew = Join-Path $env:HOME 'spaced crew'
    $spacedRepo = Join-Path $env:HOME 'spaced repo'
    $null = New-Item -ItemType Directory -Path $spacedCrew, $spacedRepo
    foreach ($file in 'crew-snapshot.ps1', 'crew-telemetry.ps1', 'crew-lib.ps1', 'crew.json') {
      Copy-Item -LiteralPath (Join-Path $crew $file) -Destination $spacedCrew
    }
    $originalCrew = $script:CrewDir
    try {
      $script:CrewDir = $spacedCrew
      Start-CrewSnapshot -Snapshot system -Reason job_start -JobId 'spaced-paths' -RepoPath $spacedRepo -Cfg $cfg
    } finally { $script:CrewDir = $originalCrew }
    $timer.Restart()
    do {
      $spacedSnapshot = Read-TestTelemetry 'system' (Join-Path $spacedCrew 'telemetry') | Where-Object jobId -eq 'spaced-paths'
      if (-not $spacedSnapshot) { Start-Sleep -Milliseconds 100 }
    } while (-not $spacedSnapshot -and $timer.Elapsed.TotalSeconds -lt 10)
    Check 'Windows snapshot gets repo disk with spaces in both paths' ($null -ne $spacedSnapshot.diskFreeGB.repo)
  }

  $stall = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  $stall.Start()
  try {
    $cfg.telemetry.endpoints = @(1..3 | ForEach-Object { "http://127.0.0.1:$($stall.LocalEndpoint.Port)/stall$_" })
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Write-CrewNetworkSnapshot -Reason heartbeat -Cfg $cfg
    $failedProbe = (Read-TestTelemetry 'network' | Select-Object -Last 1)
    Check 'loopback probes share one deadline and cannot trigger bandwidth sampling' (@($failedProbe.endpoints | Where-Object error -eq 'http_timeout').Count -eq 3 -and $failedProbe.offline -and $null -eq $failedProbe.bandwidth -and $timer.Elapsed.TotalSeconds -lt 2.5)
  } finally { $stall.Stop() }

  $cfg.telemetry.endpoints = @('http://nonexistent.invalid')
  Write-CrewNetworkSnapshot -Reason heartbeat -Cfg $cfg
  $offline = Read-TestTelemetry 'network' | Select-Object -Last 1
  Check 'reachable Ollama does not clear offline when external DNS fails' ($offline.offline -and -not $offline.endpoints[0].ok -and $offline.endpoints[1].host -eq 'localhost' -and $null -ne $offline.endpoints[1].ttfbMs -and $offline.endpoints[1].status -gt 0 -and $null -eq $offline.bandwidth)
  $old = Join-Path $telemetryDir 'events-20000101.jsonl'
  '{}' | Set-Content -LiteralPath $old -Encoding utf8NoBOM
  $retentionDays = $cfg.telemetry.retentionDays
  $cfg.telemetry.retentionDays = 1.5
  Remove-CrewTelemetryExpired $cfg
  Check 'fractional retention does not delete expired files' (Test-Path -LiteralPath $old)
  $cfg.telemetry.retentionDays = $retentionDays
  pwsh -NoProfile -File (Join-Path $crew 'crew-heartbeat.ps1') | Out-Null
  Check 'heartbeat deletes expired files and writes snapshots' (-not (Test-Path -LiteralPath $old) -and (Read-TestTelemetry 'system' | Select-Object -Last 1).reason -eq 'heartbeat' -and (Read-TestTelemetry 'network' | Select-Object -Last 1).reason -eq 'heartbeat')
  Check 'heartbeat bandwidth is throttled' ($null -eq (Read-TestTelemetry 'network' | Select-Object -Last 1).bandwidth)
  $privateText = Get-ChildItem -LiteralPath $telemetryDir -File | Get-Content -Raw | Out-String
  Check 'no brief marker, job name, guard filename, unknown model, or query string in telemetry' ($privateText -notmatch "$marker|telemetry Codex|telemetry local|telemetry guarded|telemetry-(allowed|extra)\.py|private-ollama-model|\?endpoint=|\?bandwidth=")
  $eventFile = Get-ChildItem -LiteralPath $telemetryDir -Filter 'events-*.jsonl' | Sort-Object Name | Select-Object -Last 1
  $reader = [IO.File]::Open($eventFile.FullName, 'Open', 'Read', 'ReadWrite')
  try {
    Write-CrewEvent -JobId 'shared-reader' -Type 'job.requested' -Cfg $cfg
    Check 'telemetry can append while a reader has the file open' ([bool](Read-TestTelemetry 'events' | Where-Object jobId -eq 'shared-reader'))
  } finally { $reader.Dispose() }
} finally {
  Remove-Job $server -Force
  $env:CREW_TELEMETRY = '0'
  Write-CrewFileAtomic -Path $configFile -Text $telemetryConfig
  $cfg = Read-CrewConfig
}

}

. Invoke-TestSection -SectionName 'two jobs at once (locking)' -SectionBody {
$env:STUB_SLEEP = '2'
$window = @{}
if ($IsWindows) { $window.WindowStyle = 'Hidden' }
$brief = Join-Path $env:HOME 'brief.md'
$p1 = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', "`"$task`"", '-Name', 'para1', '-Repo', "`"$work`"", '-Mode', 'read', '-Tier', 'bulk', '-BriefFile', "`"$brief`"") @window -PassThru -RedirectStandardOutput (Join-Path $env:HOME 'p1.txt')
$p2 = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', "`"$task`"", '-Name', 'para2', '-Repo', "`"$work`"", '-Mode', 'read', '-Tier', 'bulk', '-BriefFile', "`"$brief`"") @window -PassThru -RedirectStandardOutput (Join-Path $env:HOME 'p2.txt')
$p1.WaitForExit(60000) | Out-Null; $p2.WaitForExit(60000) | Out-Null
Check 'parallel jobs both done' (((Get-Content (Join-Path $env:HOME 'p1.txt') -Raw) -match 'DONE') -and ((Get-Content (Join-Path $env:HOME 'p2.txt') -Raw) -match 'DONE'))
$env:STUB_SLEEP = '0'

}

. Invoke-TestSection -SectionName 'local jobs' -SectionBody {
$server = Start-TestOllama
try {
  $localDoctor = pwsh -NoProfile -File $doctor | Out-String
  Check 'doctor reports reachable Ollama and checks local tiers separately' ($LASTEXITCODE -eq 1 -and $localDoctor -match 'Ollama\s+OK\s+API reachable' -and
    $localDoctor -match 'Model \(local\)\s+OK' -and $localDoctor -match 'Model \(local-plus\)\s+action needed') $localDoctor
  $firstLocal = pwsh -NoProfile -File $task -Name 'local-first bulk' -Repo $work -Mode read -Tier bulk -BriefFile $brief 2>&1 | Out-String
  $localJob = Read-CrewJobs | Where-Object { $_.name -eq 'local-first bulk' }
  Check 'ready Ollama gets bulk by default and records local-first' ($LASTEXITCODE -eq 0 -and $localJob.tier -eq 'local' -and $localJob.fallbackFrom -eq 'bulk' -and $localJob.reason -eq 'local-first') $firstLocal
  Check 'standard prefers local-plus and hard never maps' ((Get-CrewWorkerTier $cfg 'standard' 'read' $false $false $false).localTier -eq 'local-plus' -and -not (Get-CrewWorkerTier $cfg 'hard' 'read' $false $true $true).localTier)
  $largeRoute = Get-CrewWorkerTier $cfg 'standard' 'write' $false $false $false -GitTop $guardRepo -AllowedPatterns 'large-*.txt'
  $smallRoute = Get-CrewWorkerTier $cfg 'standard' 'write' $false $false $false -GitTop $guardRepo -AllowedPatterns 'small-edit.txt'
  $explicitRoute = Get-CrewWorkerTier $cfg 'local' 'write-inplace' $false $false $false -GitTop $guardRepo -AllowedPatterns 'large-edit.txt'
  $explicitPlusRoute = Get-CrewWorkerTier $cfg 'local-plus' 'write' $false $false $false -GitTop $guardRepo -AllowedPatterns 'large-edit.txt'
  Check '25 KB tracked glob stays on Codex and 5 KB literal may route locally' ($largeRoute.tier -eq 'standard' -and -not $largeRoute.localTier -and $largeRoute.reason -eq 'file too large for local' -and $smallRoute.localTier -eq 'local-plus')
  Check 'large files override explicit local and local-plus requests' ($explicitRoute.tier -eq 'bulk' -and $explicitPlusRoute.tier -eq 'standard' -and $explicitRoute.reason -eq 'file too large for local' -and $explicitPlusRoute.reason -eq 'file too large for local')
  $cfg.routing.localFirst = $false
  Check 'Codex saver maps both bulk and standard with local-first off' ((Get-CrewWorkerTier $cfg 'standard' 'read' $false $true $false).localTier -eq 'local-plus' -and (Get-CrewWorkerTier $cfg 'bulk' 'read' $false $true $false).localTier -eq 'local')
  $cfg.routing.localFirst = $true
  $force = pwsh -NoProfile -File $task -Name 'forced Codex' -Repo $work -Mode read -Tier bulk -NoLocal -BriefFile $brief 2>&1 | Out-String
  $forceJob = Read-CrewJobs | Where-Object { $_.name -eq 'forced Codex' }
  Check 'NoLocal uses Codex even with ready Ollama' ($LASTEXITCODE -eq 0 -and $forceJob.provider -eq 'codex' -and $forceJob.noLocal -and -not $forceJob.fallbackFrom) $force
  Set-CodexLimited (Get-Date).AddSeconds(10) 'local jobs test'
  $forcedLimit = pwsh -NoProfile -File $task -Name 'forced Codex limit' -Repo $work -Mode read -Tier bulk -NoLocal -BriefFile $brief 2>&1 | Out-String
  Check 'NoLocal does not fall back when Codex is limited' ($LASTEXITCODE -eq 5 -and $forcedLimit -match 'Codex is at its usage limit') $forcedLimit
  $local = pwsh -NoProfile -File $task -Name 'local test' -Repo $work -Mode read -Tier local -BriefFile $brief 2>&1 | Out-String
  Check 'local job runs while Codex is limited' ($LASTEXITCODE -eq 0 -and $local -match 'DONE' -and $local -notmatch 'Codex usage now') $local
  $argsLog = Get-Content (Join-Path $env:HOME 'stub-args.log')
  Check 'local job passes the OSS flags, tagged model and read-only sandbox' (
    ($argsLog -match '^model_catalog_json=.*model-catalog\.json') -and '--oss' -in $argsLog -and '--local-provider' -in $argsLog -and 'ollama' -in $argsLog -and
    'crew-qwen3.5-4b:latest' -in $argsLog -and '--ignore-user-config' -in $argsLog -and 'read-only' -in $argsLog -and
    'approval_policy="never"' -in $argsLog -and (-not $IsWindows -or 'windows.sandbox="elevated"' -in $argsLog))

  $toolRepo = Join-Path $env:HOME 'edit-tools'
  New-Item -ItemType Directory -Path $toolRepo | Out-Null
  [IO.File]::WriteAllText((Join-Path $toolRepo 'a.txt'), "one`r`ntwo`r`ntwo`r`n")
  $calls = @(
    @{ name = 'edit_file'; arguments = @{ path = 'a.txt'; old_text = "one`ntwo"; new_text = "1`n`$&" } }
    @{ name = 'edit_file'; arguments = @{ path = 'a.txt'; old_text = 'missing'; new_text = 'x' } }
    @{ name = 'create_file'; arguments = @{ path = '../outside.txt'; content = 'x' } }
    @{ name = 'create_file'; arguments = @{ path = '.git/hooks/pre-commit'; content = 'x' } }
    @{ name = 'create_file'; arguments = @{ path = 'a.txt'; content = 'x' } }
    @{ name = 'create_file'; arguments = @{ path = 'sub/new.txt'; content = 'new' } }
    @{ name = 'read_file'; arguments = @{ path = 'a.txt' } }
    @{ name = 'edit_file'; arguments = @{ path = 'mixed.txt'; old_text = "b`nc"; new_text = "B`nC" } }
    @{ name = 'edit_file'; arguments = @{ path = 'mixed.txt'; old_text = 'xx'; new_text = 'y' } }
    @{ name = 'edit_file'; arguments = @{ path = 'linked.txt'; old_text = 'shared'; new_text = 'x' } }
    @{ name = 'create_file'; arguments = @{ path = '.git./config'; content = 'x' } }
    @{ name = 'read_file'; arguments = @{ path = (Join-Path $toolRepo 'a.txt') } }
  )
  [IO.File]::WriteAllText((Join-Path $toolRepo 'mixed.txt'), "a`r`nb`nc`nxxx`r`n")
  $sharedFile = Join-Path $env:HOME 'shared.txt'
  [IO.File]::WriteAllText($sharedFile, 'shared')
  New-Item -ItemType HardLink -Path (Join-Path $toolRepo 'linked.txt') -Target $sharedFile | Out-Null
  $requests = for ($i = 0; $i -lt $calls.Count; $i++) { @{ jsonrpc = '2.0'; id = $i; method = 'tools/call'; params = $calls[$i] } | ConvertTo-Json -Compress -Depth 5 }
  $replies = @($requests | node (Join-Path $crew 'crew-edit-mcp.mjs') $toolRepo | ConvertFrom-Json)
  $edited = [IO.File]::ReadAllText((Join-Path $toolRepo 'a.txt'))
  Check 'local edit tool keeps line endings and literal text' ($edited -ceq "1`r`n`$&`r`ntwo`r`n" -and $replies[6].result.content[0].text -ceq "1`n`$&`ntwo`n") $edited
  Check 'local edit tools refuse unsafe or failed edits' (@($replies[1..4] | Where-Object { $_.result.isError }).Count -eq 4 -and -not (Test-Path (Join-Path $env:HOME 'outside.txt')) -and -not (Test-Path (Join-Path $toolRepo '.git')))
  Check 'local edit tool keeps mixed line endings outside the edit' ([IO.File]::ReadAllText((Join-Path $toolRepo 'mixed.txt')) -ceq "a`r`nB`nC`nxxx`r`n")
  Check 'local edit tools refuse ambiguous, hard-linked, disguised and absolute paths' (@($replies[8..11] | Where-Object { $_.result.isError }).Count -eq 4 -and [IO.File]::ReadAllText($sharedFile) -ceq 'shared' -and -not (Get-ChildItem $toolRepo -Filter '*.tmp'))
  Check 'local edit tool creates files in new folders' ([IO.File]::ReadAllText((Join-Path $toolRepo 'sub/new.txt')) -ceq 'new')

  Set-CodexLimited (Get-Date).AddSeconds(10) 'local fallback test'
  $fallback = pwsh -NoProfile -File $task -Name 'fallback test' -Repo $work -Mode read -Tier bulk -BriefFile $brief 2>&1 | Out-String
  Check 'limited bulk job reports fallback' ($LASTEXITCODE -eq 0 -and $fallback -match 'Fallback: bulk -> local') $fallback
  $fallbackJob = Read-CrewJobs | Where-Object { $_.name -eq 'fallback test' }
  Check 'fallback recorded with its provider and original tier' ($fallbackJob.provider -eq 'ollama' -and $fallbackJob.tier -eq 'local' -and $fallbackJob.fallbackFrom -eq 'bulk')
  $missing = pwsh -NoProfile -File $task -Name 'missing base test' -Repo $work -Mode read -Tier standard -BriefFile $brief 2>&1 | Out-String
  Check 'standard job stays on Codex when the local model is missing' ($LASTEXITCODE -eq 5 -and $missing -notmatch 'Fallback:' -and (Read-CrewJobs | Where-Object { $_.name -eq 'missing base test' }).routingReason -eq 'local worker missing') $missing
  $explicit = pwsh -NoProfile -File $task -Name 'explicit local missing' -Repo $work -Mode read -Tier local-plus -BriefFile $brief 2>&1 | Out-String
  Check 'explicit local tier names the missing base model' ($LASTEXITCODE -eq 3 -and $explicit -match 'ollama pull qwen3\.5:9b') $explicit
  $review = pwsh -NoProfile -File $task -Name 'review stays on Codex' -Repo $work -Mode read -Tier review -BriefFile $brief 2>&1 | Out-String
  Check 'review tier does not fall back' ($LASTEXITCODE -eq 5 -and $review -notmatch 'Fallback:') $review

  $env:STUB_SLEEP = '5'
  $first = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', "`"$task`"", '-Name', 'local-active', '-Repo', "`"$work`"", '-Mode', 'read', '-Tier', 'local', '-BriefFile', "`"$brief`"") @window -PassThru -RedirectStandardOutput (Join-Path $env:HOME 'local-active.txt')
  $activeBy = (Get-Date).AddSeconds(15)
  do {
    $active = Read-CrewJobs | Where-Object { $_.name -eq 'local-active' -and (Test-JobAlive $_) }
    if (-not $active) { Start-Sleep -Milliseconds 100 }
  } while (-not $active -and -not $first.HasExited -and (Get-Date) -lt $activeBy)
  $busy = pwsh -NoProfile -File $task -Name 'local-busy' -Repo $work -Mode read -Tier local -BriefFile $brief 2>&1 | Out-String
  Check 'only one local job can run at once' ($active -and $LASTEXITCODE -eq 3 -and $busy -match '1 local jobs are already running') $busy
  $first.WaitForExit(30000) | Out-Null
  $env:STUB_SLEEP = '0'
} finally { Remove-Job $server -Force }
$down = pwsh -NoProfile -File $task -Name 'local-down' -Repo $work -Mode read -Tier local -BriefFile $brief 2>&1 | Out-String
Check 'local job refused while Ollama is down' ($LASTEXITCODE -eq 3 -and $down -match 'Ollama is not ready') $down
$localQueue = pwsh -NoProfile -File $task -Name 'local-queued' -Repo $work -Mode read -Tier local -BriefFile $brief -Queue 2>&1 | Out-String
Check 'local job queues while Ollama is down' ($LASTEXITCODE -eq 6 -and $localQueue -match 'Ollama is not ready') $localQueue
Set-CodexLimited (Get-Date).AddSeconds(10) 'local queue test'
$server = Start-TestOllama
try {
  $doneBy = (Get-Date).AddSeconds(30)
  do {
    $queuedLocal = Read-CrewJobs | Where-Object { $_.name -eq 'local-queued' -and $_.status -eq 'done' }
    if (-not $queuedLocal) { Start-Sleep -Milliseconds 200 }
  } while (-not $queuedLocal -and (Get-Date) -lt $doneBy)
  Check 'dispatcher runs queued local job before Codex resets' ($null -ne $queuedLocal -and (Get-CodexUsage).limitedUntil) $localQueue
  $null = pwsh -NoProfile -File $task -Name 'standard-queued' -Repo $work -Mode read -Tier standard -BriefFile $brief -Queue 2>&1
  $doneBy = (Get-Date).AddSeconds(45)
  do {
    $queuedStandard = Read-CrewJobs | Where-Object { $_.name -eq 'standard-queued' -and $_.status -eq 'done' }
    if (-not $queuedStandard) { Start-Sleep -Milliseconds 200 }
  } while (-not $queuedStandard -and (Get-Date) -lt $doneBy)
  Check 'queued standard job runs on Codex when the local model is missing' ($queuedStandard.provider -eq 'codex')
  $usage = pwsh -NoProfile -File (Join-Path $crew 'crew-usage.ps1') 2>&1 | Out-String
  Check 'usage reports Ollama and model availability' ($usage -match 'Ollama up; crew-qwen3\.5-4b:latest present, crew-qwen3\.5-9b:latest missing') $usage
} finally { Remove-Job $server -Force }
Remove-Item -LiteralPath (Join-Path $crew 'codex-limited.json')

}

. Invoke-TestSection -SectionName 'limit hit mid-run is requeued' -SectionBody {
$env:CREW_TELEMETRY = '1'
Set-Content (Join-Path $env:HOME 'stub-limit') 'on'
$l = pwsh -NoProfile -File $task -Name 'limit test' -Repo $work -Mode read -Tier bulk -BriefFile (Join-Path $env:HOME 'brief.md') -Session t 2>&1 | Out-String
$code = $LASTEXITCODE
Remove-Item (Join-Path $env:HOME 'stub-limit')
Check 'limit hit -> requeued (exit 6)' ($code -eq 6) "exit $code $l"
Check 'limit marker written' (Test-Path (Join-Path $crew 'codex-limited.json'))
$firstAttempt = Read-CrewJobs | Where-Object name -eq 'limit test'
Check 'requeue records active time and a UTC epoch timestamp' ($firstAttempt.telemetry.activeMs -gt 0 -and $firstAttempt.telemetry.requeuedTs -is [long])

}

. Invoke-TestSection -SectionName 'queue + dispatcher resume after reset' -SectionBody {
$env:CREW_TELEMETRY = '0'
$q = pwsh -NoProfile -File $task -Name 'queued test' -Repo $work -Mode read -Tier bulk -BriefFile (Join-Path $env:HOME 'brief.md') -Session t -Queue -NoLocal -AllowedFiles 'a.py' 2>&1 | Out-String
Check 'queued (exit 6)' ($LASTEXITCODE -eq 6) $q
$optedOut = Read-CrewJobs | Where-Object name -eq 'queued test'
Check 'queue persists telemetry opt-out' ($optedOut.telemetryOptOut -eq $true)
# Simulate a record queued before telemetry existed: no category fields.
$legacyRecord = Join-Path $optedOut.dir 'job.json'
$legacyJob = Get-Content -LiteralPath $legacyRecord -Raw | ConvertFrom-Json -AsHashtable
$legacyJob.Remove('category'); $legacyJob.Remove('categoryInferred')
Write-CrewFileAtomic -Path $legacyRecord -Text ($legacyJob | ConvertTo-Json -Depth 5)
$startedBy = (Get-Date).AddSeconds(15)
do {
  $running = (Test-Path -LiteralPath $dispatchLog) -and (Test-CrewDispatcherRunning)
  if (-not $running) { Start-Sleep -Milliseconds 200 }
} while (-not $running -and (Get-Date) -lt $startedBy)
Check 'dispatcher running after caller exited' $running
$dispatcherFile = Join-Path $crew 'codex-dispatch.ps1'
$processArgs = @{ FilePath = (Get-PwshPath); ArgumentList = @('-NoProfile', '-File', ('"' + $dispatcherFile + '"')); PassThru = $true }
if ($IsWindows) { $processArgs.WindowStyle = 'Hidden' }
$duplicate = Start-Process @processArgs
try {
  $exited = $duplicate.WaitForExit(5000)
  Check 'a second dispatcher exits without starting, leaving the first running' ($exited -and $duplicate.ExitCode -eq 0 -and
    (Test-CrewDispatcherRunning -ReadOnly) -and -not (Select-String -LiteralPath $dispatchLog -SimpleMatch -Pattern "dispatcher started (pid $($duplicate.Id))"))
  $removed = @(Remove-CrewStaleLock)
  Check 'stale cleanup leaves the live dispatcher lock intact' ('dispatcher.lock' -notin $removed -and (Test-CrewDispatcherRunning -ReadOnly))
} finally { if (-not $duplicate.HasExited) { Stop-Process -InputObject $duplicate } }
$snapshot = Get-Content -LiteralPath (Join-Path $crew 'dispatcher-env.json') -Raw | ConvertFrom-Json -AsHashtable
$keys = 'PATH', 'HOME', 'CODEX_HOME', 'CLAUDE_CONFIG_DIR'
Check 'dispatcher saved only its four environment variables' ($snapshot.Count -eq $keys.Count)
foreach ($key in $keys) { Check "dispatcher saved $key" ($snapshot[$key] -ceq [Environment]::GetEnvironmentVariable($key)) }
Stop-TestDispatcher
Check 'dispatcher is stopped with jobs still queued' (-not (Test-CrewDispatcherRunning) -and @(Read-CrewJobs | Where-Object { $_.status -eq 'queued' }).Count -gt 0)
$heartbeatLog = Join-Path $crew 'heartbeat.log'
$heartbeat = Join-Path $crew 'crew-heartbeat.ps1'
Set-CodexLimited (Get-Date).AddSeconds(5) 'test'
$env:CREW_TELEMETRY = '1'
$tick = pwsh -NoProfile -File $heartbeat 2>&1 | Out-String
Check 'heartbeat quietly starts dispatcher and removes its stale lock' ($LASTEXITCODE -eq 0 -and -not $tick.Trim() -and (Get-Content -LiteralPath $heartbeatLog -Raw) -match 'removed stale locks: .*dispatcher\.lock.*; started dispatcher') $tick
$deadline = (Get-Date).AddSeconds(30)
do {
  $j = @(Read-CrewJobs | Where-Object { $_.name -in 'queued test', 'limit test' })
  $doneBoth = $j.Count -eq 2 -and @($j | Where-Object { $_.status -eq 'done' }).Count -eq 2
  if (-not $doneBoth) { Start-Sleep -Milliseconds 200 }
} while (-not $doneBoth -and (Get-Date) -lt $deadline)
Check 'queued and requeued jobs ran after reset' $doneBoth (Get-Content (Join-Path $crew 'dispatcher.log') -Raw)
$resumed = $j | Where-Object { $_.name -eq 'queued test' }
Check 'queued retry preserves NoLocal and resumes a record without a category' ($resumed.status -eq 'done' -and $resumed.noLocal -and $resumed.provider -eq 'codex' -and $resumed.category)
Check 'queued retry preserves the allowlist' ($resumed.allowedFiles.Count -eq 1 -and $resumed.allowedFiles[0] -ceq 'a.py')
$limitRetry = $j | Where-Object name -eq 'limit test'
Check 'limit retry adds active time and measures queue wait' ($limitRetry.telemetry.totalMs -ge ($firstAttempt.telemetry.activeMs + $limitRetry.telemetry.phases.worker_run) -and $limitRetry.telemetry.queueWaitMs -gt 0)
Check 'queued retry honors saved opt-out after telemetry is re-enabled' ($resumed.telemetryOptOut -eq $true -and $null -eq $resumed.telemetry -and -not (Read-TestTelemetry 'events' | Where-Object jobId -eq $resumed.id))
$env:CREW_TELEMETRY = '0'
Stop-TestDispatcher

}

. Invoke-TestSection -SectionName 'timeout kills the process tree' -SectionBody {
$cfg | Add-Member -NotePropertyName timeoutSeconds -NotePropertyValue 5
Write-CrewFileAtomic -Path $configFile -Text ($cfg | ConvertTo-Json -Depth 6)
$env:STUB_SLEEP = '300'
$t = pwsh -NoProfile -File $task -Name 'timeout test' -Repo $work -Mode read -Tier bulk -BriefFile (Join-Path $env:HOME 'brief.md') -Session t 2>&1 | Out-String
Check 'timed out (exit 2)' ($LASTEXITCODE -eq 2) $t
$timeoutJob = Read-CrewJobs | Where-Object { $_.name -eq 'timeout test' }
Check 'job records the seconds override and reports the effective limit' ($timeoutJob.timeoutMin -eq 10 -and $timeoutJob.timeoutSec -eq 5 -and $t -match '5-second limit') $t
$cfg.PSObject.Properties.Remove('timeoutSeconds')
Write-CrewFileAtomic -Path $configFile -Text ($cfg | ConvertTo-Json -Depth 6)
$deadline = (Get-Date).AddSeconds(5)
do {
  if ($IsWindows) {
    $left = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'node.exe'" -ErrorAction Stop | Where-Object { $_.CommandLine -match [regex]::Escape($stub) })
  } else {
    $left = @(/bin/ps -axww -o comm=,args= | Where-Object { $_ -match '^\s*(?:\S*/)?sleep\s+.*\b300\b' })
    if ($LASTEXITCODE -ne 0) { break }
  }
  if ($left.Count -gt 0) { Start-Sleep -Milliseconds 200 }
} while ($left.Count -gt 0 -and (Get-Date) -lt $deadline)
if (-not $IsWindows) { Check 'can inspect running processes' ($LASTEXITCODE -eq 0) }
Check 'no stray codex process left' ($left.Count -eq 0) "$($left.Count) left"
$env:STUB_SLEEP = '0'

}

. Invoke-TestSection -SectionName 'board and status line' -SectionBody {
$b = pwsh -NoProfile -File (Join-Path $crew 'codex-jobs.ps1') -Last 100 2>&1 | Out-String
$b = pwsh -NoProfile -File (Join-Path $crew 'codex-jobs.ps1') -Last 60 2>&1 | Out-String
Check 'board renders provider and local slot status' ($b -match 'Codex crew' -and $b -match 'read test' -and $b -match 'Local: Ollama down, 0/1 running' -and $b -match 'local\s+local\s+crew-qwen') $b
$e5 = [DateTimeOffset]::Now.AddHours(2).ToUnixTimeSeconds()
$s = '{"rate_limits":{"five_hour":{"used_percentage":64,"resets_at":' + $e5 + '},"seven_day":{"used_percentage":30,"resets_at":' + $e5 + '}}}' | pwsh -NoProfile -File (Join-Path $crew 'crew-statusline.ps1') 2>&1 | Out-String
Check 'status line saves Claude usage and shows mode' ($s -match 'Claude 5h 64%' -and $s -match 'claude-saver') $s

}

. Invoke-TestSection -SectionName 'log rotation' -SectionBody {
& {
  $logFile = Join-Path $work 'dispatcher.log'
  $oversized = 'x' * (257 * 1KB)
  Set-Content -LiteralPath $logFile -Value $oversized -NoNewline -Encoding ascii
  Set-Content -LiteralPath "$logFile.1" -Value 'older log'
  $dispatch = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $crew 'codex-dispatch.ps1'), [ref]$null, [ref]$null)
  $logger = $dispatch.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-DispatchLog' }, $false)
  . ([scriptblock]::Create($logger.Extent.Text))
  Write-DispatchLog 'rotation test'
  Check 'oversized dispatcher log replaces the old archive' ((Get-Content -LiteralPath "$logFile.1" -Raw) -ceq $oversized)
  Check 'new dispatcher log is small and contains the new entry' ((Get-Item -LiteralPath $logFile).Length -lt 1KB -and (Get-Content -LiteralPath $logFile -Raw) -match 'rotation test')
}

}

. Invoke-TestSection -SectionName 'prune' -SectionBody {
$oldEnd = (Get-Date).AddDays(-10).ToString('s')
$recentEnd = (Get-Date).AddDays(-1).ToString('s')
foreach ($record in @(
  @{ id = 'prune-old'; status = 'done'; ended = $oldEnd },
  @{ id = 'prune-journal'; status = 'done'; ended = $oldEnd },
  @{ id = 'prune-undo'; status = 'done'; ended = $oldEnd },
  @{ id = 'prune-recent'; status = 'failed'; ended = $recentEnd },
  @{ id = 'prune-queued'; status = 'queued'; ended = $oldEnd },
  @{ id = 'prune-starting'; status = 'starting'; ended = $oldEnd },
  @{ id = 'prune-running'; status = 'running'; ended = $oldEnd }
)) {
  $run = Join-Path $RunsDir $record.id
  New-Item -ItemType Directory -Path $run | Out-Null
  if ($record.id -in 'prune-journal', 'prune-undo') { $null = [IO.Directory]::CreateDirectory((Join-Path $run ($record.id.Replace('prune-', 'apply-')))) }
  $record | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $run 'job.json')
}
$jobsScript = Join-Path $crew 'codex-jobs.ps1'
$writeJob = Read-CrewJobs | Where-Object { $_.name -eq 'write test' }
$writeRecord = Join-Path $writeJob.dir 'job.json'
$writeData = Get-Content -LiteralPath $writeRecord -Raw | ConvertFrom-Json -DateKind String
$writeData.ended = $oldEnd
$writeData | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $writeRecord
$preview = pwsh -NoProfile -File $jobsScript -Prune -OlderThanDays 7 -DryRun 2>&1 | Out-String
Check 'prune dry run lists both old jobs without deleting them' ($LASTEXITCODE -eq 0 -and $preview -match 'Would prune 2 job\(s\)' -and (Test-Path (Join-Path $RunsDir 'prune-old')) -and (Test-Path $writeJob.worktree)) $preview
$pruned = pwsh -NoProfile -File $jobsScript -Prune -OlderThanDays 7 2>&1 | Out-String
Check 'prune skips both kinds of saved patch records' ($pruned -match 'skip prune-undo:.*apply-undo' -and $pruned -match 'skip prune-journal:.*apply-journal' -and
  [IO.Directory]::Exists((Join-Path $RunsDir 'prune-undo' 'apply-undo')) -and [IO.Directory]::Exists((Join-Path $RunsDir 'prune-journal' 'apply-journal')))
Check 'prune removes the old finished job' ($LASTEXITCODE -eq 0 -and $pruned -match 'Pruned 2 job\(s\); [1-9]\d* bytes freed' -and -not (Test-Path (Join-Path $RunsDir 'prune-old'))) $pruned
Check 'prune removes the old write job and its worktree and branch' (-not (Test-Path $writeJob.dir) -and (git -C $repo worktree list | Measure-Object).Count -eq 1 -and -not (git -C $repo branch --list $writeJob.branch)) $pruned
foreach ($id in 'prune-recent', 'prune-queued', 'prune-starting', 'prune-running') {
  Check "prune keeps $id" (Test-Path (Join-Path $RunsDir $id)) $pruned
}

}

. Invoke-TestSection -SectionName 'control room' -SectionBody {
$dashboard = Join-Path $crew 'crew-dashboard.ps1'
. $dashboard
$appDir = Join-Path $crew 'app'
$index = Join-Path $appDir 'index.html'
if (-not (Test-Path -LiteralPath $index)) {
  $null = [IO.Directory]::CreateDirectory($appDir)
  [IO.File]::WriteAllText($index, '<!doctype html><title>Crew Control Room</title>')
}
Check 'remote identity removes user information and normalizes SSH and HTTPS' (
  (ConvertTo-CrewRemote 'https://example-user@example.invalid/Team/Demo.git?ignored=yes') -ceq 'example.invalid/Team/Demo' -and
  (ConvertTo-CrewRemote 'git@example.invalid:Team/Demo.git') -ceq 'example.invalid/Team/Demo')
Check 'every kind of credential is hidden and ordinary text is not changed' (
  @(foreach ($sample in ('AKIA' + 'ABCDEFGHIJKLMNOP'), ('ghp_' + 'a' * 36), ('github_pat_' + 'a' * 36), ('xoxb-' + '1' * 12), ('sk-ant-' + 'a' * 24), ('sk-' + 'a' * 24),
    ('-----BEGIN RSA ' + 'PRIVATE KEY-----'), ('DB_' + 'PASSWORD=abc'), ('Authorization: ' + 'Bearer abc')) { if ((Protect-CrewControlRoomText "x $sample") -match '\[hidden\]') { $sample } }).Count -eq 9 -and
  (Protect-CrewControlRoomText 'launch link previews and SEO') -ceq 'launch link previews and SEO')
$originA = Join-Path $work 'project-a' 'demo'
Check 'remote identity keeps nondefault ports and removes default ports' (
  (ConvertTo-CrewRemote 'ssh://git@example.invalid:2222/Team/Demo.git') -ceq 'example.invalid:2222/Team/Demo' -and
  (ConvertTo-CrewRemote 'https://demo@example.invalid:8443/Team/Demo.git') -ceq 'example.invalid:8443/Team/Demo' -and
  (ConvertTo-CrewRemote 'ssh://git@example.invalid:22/Team/Demo.git') -ceq 'example.invalid/Team/Demo' -and
  (ConvertTo-CrewRemote 'https://example.invalid:443/Team/Demo.git') -ceq 'example.invalid/Team/Demo')
$buildFolder = Join-Path $work 'control-room-build'
$null = [IO.Directory]::CreateDirectory((Join-Path $buildFolder 'app'))
$buildScript = Join-Path $buildFolder 'server.ps1'; $buildAsset = Join-Path $buildFolder 'app' 'index.html'
Write-CrewFileAtomic $buildScript 'original script'
Write-CrewFileAtomic $buildAsset 'original page'
$originalBuild = Get-CrewControlRoomBuild $buildFolder
Write-CrewFileAtomic $buildAsset 'modified page'
$assetBuild = Get-CrewControlRoomBuild $buildFolder
Write-CrewFileAtomic $buildScript 'modified script'
Check 'Control Room build changes when a script or app file changes' ($originalBuild -cmatch '^[0-9a-f]{12}$' -and $assetBuild -cne $originalBuild -and (Get-CrewControlRoomBuild $buildFolder) -cne $assetBuild)
$originB = Join-Path $work 'project-b' 'demo'
$otherA = Join-Path $work 'project-c' 'demo'
$otherB = Join-Path $work 'project-d' 'demo'
foreach ($folder in $originA, $originB, $otherA, $otherB) { $null = [IO.Directory]::CreateDirectory($folder) }
foreach ($folder in $originA, $originB) { git -C $folder init -q; git -C $folder config remote.origin.url 'git@example.invalid:Team/Demo.git' }
foreach ($name in 'package.json', '.crew.json') { [IO.File]::WriteAllText((Join-Path $otherA $name), '{broken') }
Write-CrewFileAtomic (Join-Path $otherB '.crew.json') '{"project":{"color":"violet"}}'
$projectJobs = @(
  @{ id = 'project-1'; repo = $originA; session = 'one' }, @{ id = 'project-2'; repo = $originB; session = 'one' },
  @{ id = 'project-3'; repo = $otherA; session = 'two' }, @{ id = 'project-4'; repo = $otherB; session = 'two' },
  @{ id = 'project-5'; repo = (Join-Path $work 'deleted-a' 'demo'); session = 'one' },
  @{ id = 'project-6'; repo = (Join-Path $work 'deleted-b' 'demo'); session = 'two' },
  @{ id = 'project-7'; repo = (Join-Path $work 'deleted-c' 'demo'); session = 'One' }
)
$originalCrewDir = $script:CrewDir
$alertConfig = Read-CrewConfig
$reuse = Join-Path $work 'reused-clone'
git clone -q -- $repo $reuse
git -C $reuse config remote.origin.url 'ssh://git@example.invalid:2222/Team/First.git'
$firstRun = pwsh -NoProfile -File $task -Name 'first clone identity' -Repo $reuse -Mode read -Tier bulk -NoLocal -BriefFile (Join-Path $env:HOME 'brief.md') 2>&1 | Out-String
$firstCloneJob = Read-CrewJobs | Where-Object name -eq 'first clone identity'
try {
  $script:CrewDir = Join-Path $work 'project-registry-test'
  $null = [IO.Directory]::CreateDirectory($script:CrewDir)
  $registryPath = Join-Path $script:CrewDir 'projects.json'
  Copy-Item -LiteralPath $configFile -Destination (Join-Path $script:CrewDir 'crew.json')
  [IO.File]::WriteAllText($registryPath, '{broken')
  $model = Get-CrewProjectModel $projectJobs -Register
  $projectId = $model.jobs['project-1']
  Check 'corrupt project registry is backed up and rebuilt' (@(Get-ChildItem -LiteralPath $script:CrewDir -Filter 'projects.json.bak-*').Count -eq 1 -and (Get-Content -LiteralPath $registryPath -Raw | ConvertFrom-Json).version -eq 1)
  Check 'a project with malformed settings files still loads' (($model.projects | Where-Object id -eq $model.jobs['project-3']).name -eq 'Demo')
  Check 'clones with the same remote join one project' ($projectId -eq $model.jobs['project-2'])
  Check 'same-named folders with no remote stay separate' ($model.jobs['project-3'] -ne $model.jobs['project-4'])
  Check 'the shared project profile sets the default color' (($model.projects | Where-Object id -eq $model.jobs['project-4']).defaults.color -ceq 'violet')
  Check 'a deleted folder needs an exact and unique match' ($projectId -eq $model.jobs['project-5'] -and $model.jobs['project-6'] -notin $model.jobs['project-3'], $model.jobs['project-4'] -and $projectId -ne $model.jobs['project-7'])
  $edited = (Get-CrewProjectModel $projectJobs -UpdateId $projectId -Overrides @{ name = '  Edited  '; pinned = $true }).projects | Where-Object id -eq $projectId
  $reset = (Get-CrewProjectModel $projectJobs -UpdateId $projectId -Overrides @{ name = $null }).projects | Where-Object id -eq $projectId
  $rejected = $false
  try { $null = Get-CrewProjectModel $projectJobs -UpdateId $projectId -Overrides @{ dependsOn = @($projectId) } } catch [ArgumentException] { $rejected = $true }
  Check 'project overrides trim text, reset to defaults, and reject invalid dependencies' ($edited.name -ceq 'Edited' -and $edited.pinned -and $reset.name -ceq $reset.defaults.name -and 'name' -notin $reset.overridden -and $rejected)
  $now = [DateTimeOffset]::Now; $stamp = $now.ToUnixTimeMilliseconds()
  $firstModel = Get-CrewProjectModel @($projectJobs + $firstCloneJob) -Register
  $clonePath = (Resolve-Path -LiteralPath $reuse).Path
  if ((Split-Path -Parent $clonePath) -ne (Resolve-Path -LiteralPath $work).Path) { throw 'Test clone is outside the work folder.' }
  Move-Item -LiteralPath $clonePath -Destination (Join-Path $work 'first-clone-retired')
  git clone -q -- $guardRepo $reuse
  git -C $reuse config remote.origin.url 'https://example.invalid:8443/Team/Second.git'
  $secondRun = pwsh -NoProfile -File $task -Name 'second clone identity' -Repo $reuse -Mode read -Tier bulk -NoLocal -BriefFile (Join-Path $env:HOME 'brief.md') 2>&1 | Out-String
  $previewJob = Read-CrewJobs | Where-Object name -eq 'second clone identity'
  $reused = Get-CrewProjectModel @($projectJobs + $firstCloneJob + $previewJob) -Register
  $firstProject = if ($firstCloneJob.id) { $firstModel.jobs[$firstCloneJob.id] }
  $secondProject = if ($previewJob.id) { $reused.jobs[$previewJob.id] }
  Check 'reusing a clone path keeps both projects and their own jobs' (
    $firstCloneJob.status -eq 'done' -and $previewJob.status -eq 'done' -and
    $firstCloneJob.projectKey -ceq 'remote:example.invalid:2222/team/first' -and $previewJob.projectKey -ceq 'remote:example.invalid:8443/team/second' -and
    $firstProject -and $secondProject -and $firstProject -ne $secondProject -and $reused.jobs[$firstCloneJob.id] -eq $firstProject -and
    @($reused.jobs.Values | Where-Object { $_ -eq $firstProject }).Count -eq 1 -and @($reused.jobs.Values | Where-Object { $_ -eq $secondProject }).Count -eq 1 -and
    -not ($reused.projects | Where-Object id -eq $firstProject).locations[0].exists -and ($reused.projects | Where-Object id -eq $secondProject).locations[0].exists) ($firstRun + $secondRun)
  $recentId = $now.AddDays(-2).ToString('MMdd-HHmmss') + '-f001'
  $olderId = $now.AddDays(-45).ToString('MMdd-HHmmss') + '-f002'
  $null = Get-CrewProjectModel @($projectJobs + @(@{ id = $recentId; repo = $originA }, @{ id = $olderId; repo = $originA })) $now -Register
  $script:CrewDashboardAnalyticsCache['test'] = @{}
  $prunedModel = Get-CrewProjectModel $projectJobs $now
  Check 'pruned job mappings survive retention and expire with the analytics cache' ($prunedModel.jobs[$recentId] -eq $projectId -and -not $prunedModel.jobs.Contains($olderId) -and -not $script:CrewDashboardAnalyticsCache.ContainsKey('test'))
  $rows = @(
    @{ id = 'failed'; name = 'Repeat'; projectId = $projectId; status = 'failed'; endTs = $stamp - 1000 },
    @{ id = 'refusal-a'; name = 'First'; projectId = $projectId; status = 'refused'; endTs = $stamp; reason = 'Missing worker. Run: ollama pull sample' },
    @{ id = 'refusal-b'; name = 'Second'; projectId = $projectId; status = 'refused'; endTs = $stamp - 1000; reason = 'missing  worker. run: ollama pull sample' }
  )
  $alerts = @(Get-CrewAlert $rows @($edited) @{} @{} $alertConfig @{} $now)
  $group = $alerts | Where-Object kind -eq 'tasks-refused'
  Check 'alerts group tasks that could not start and offer the command' ($group.count -eq 2 -and $group.action.command -ceq 'ollama pull sample')
  $failed = $alerts | Where-Object kind -eq 'task-failed'
  $dismissed = Get-CrewProjectModel $projectJobs -AlertId $failed.id -Dismissed $true -Now $now
  $alerts = @(Get-CrewAlert $rows @($edited) @{} @{} $alertConfig @{} $now $dismissed.dismissed)
  $health = Get-CrewProjectHealth $edited $rows $alerts ($stamp - 30 * 86400000L)
  Check 'dismissed alerts remain visible but do not count toward project health' (($alerts | Where-Object id -eq $failed.id).dismissed -and $health.openAlerts.critical -eq 0 -and $health.health -eq 'problem' -and $health.healthReason -match 'latest tasks')
  $rows += @{ id = 'success'; name = 'Repeat'; projectId = $projectId; status = 'done'; endTs = $stamp }
  Check 'a newer successful run clears task failure alerts' ('task-failed' -notin @(Get-CrewAlert $rows @($edited) @{} @{} $alertConfig @{} $now).kind)
  $alertParams = @{ Jobs = $rows; Projects = @($edited); Usage = @{}; Mode = @{}; Config = $alertConfig; Now = $now }
  $lowDisk = @{ computer = @{ ts = $stamp; diskFreeGB = 7 } }
  $observation = @{ active = @{}; available = @{} }
  $diskAlert = Get-CrewAlert @alertParams -Samples $lowDisk -Observation $observation | Where-Object kind -eq 'computer'
  $dismissed = Get-CrewProjectModel $projectJobs -AlertId $diskAlert.id -Dismissed $true -Evidence $observation.active[$diskAlert.id] -Now $now
  $unavailable = @{ active = @{}; available = @{} }
  $null = Get-CrewAlert @alertParams -Samples @{} -Observation $unavailable
  Clear-CrewAlertDismissal $dismissed.dismissed $unavailable
  $stillDismissed = (Get-CrewProjectModel $projectJobs).dismissed
  $recovered = @{ active = @{}; available = @{} }
  $null = Get-CrewAlert @alertParams -Samples @{ computer = @{ ts = $stamp; diskFreeGB = 30 } } -Observation $recovered
  Clear-CrewAlertDismissal $stillDismissed $recovered
  $repeat = Get-CrewAlert @alertParams -Samples $lowDisk -Dismissed (Get-CrewProjectModel $projectJobs).dismissed | Where-Object kind -eq 'computer'
  Check 'a dismissal survives a missing reading but clears after recovery and recurrence' ($stillDismissed.Contains($diskAlert.id) -and $repeat.id -ceq $diskAlert.id -and -not $repeat.dismissed)
  $alertParams.Jobs = @(
    @{ id = 'waiting-local'; projectId = $projectId; provider = 'ollama'; status = 'queued'; queuedTs = $stamp - 7200000 },
    @{ id = 'waiting-codex'; projectId = $projectId; provider = 'codex'; status = 'queued'; queuedTs = $stamp - 7200000 },
    @{ id = 'waiting-repo'; projectId = $projectId; provider = 'codex'; status = 'queued'; queuedTs = $stamp - 7200000; reason = 'job another is already editing this repository' }
  )
  $alertParams.Mode = @{ codexOut = $true; codexResets = $now.AddHours(2).LocalDateTime }
  $queue = @(Get-CrewAlert @alertParams -Samples @{} | Where-Object kind -eq 'queue-stuck')
  $codexQueue = $queue | Where-Object { 'waiting-codex' -in $_.jobIds }
  Check 'queued work is grouped by blocker and only Codex can be downgraded' ($queue.Count -eq 3 -and
    ($queue | Where-Object { 'waiting-local' -in $_.jobIds }).detail -ceq 'Local AI is off or busy.' -and
    $codexQueue.severity -ceq 'info' -and $codexQueue.detail -match 'available again at' -and
    @($queue | Where-Object severity -eq 'warning').Count -eq 2)
} finally { $script:CrewDir = $originalCrewDir }
$stateTimer = [Diagnostics.Stopwatch]::StartNew()
$dashboardState = Get-CrewDashboardState
Write-Output "dashboard state built in $($stateTimer.ElapsedMilliseconds) ms"
Check 'dashboard reads jobs, usage and mode directly' ($dashboardState.jobs.Count -gt 0 -and $dashboardState.usage.claude.fiveHour -eq 64 -and [bool]$dashboardState.mode)
$oldDashboardUsage = Get-CrewDashboardUsage -Usage @{ asOf = (Get-Date).AddMinutes(-48); source = 'log' } -Attempt @{ error = 'Codex is not signed in.' }
Check 'dashboard state exposes reading age, source and stale metadata' (
  $dashboardState.usage.claude.source -eq 'status-line' -and $dashboardState.usage.claude.asOfTs -gt 0 -and
  $null -ne $dashboardState.usage.claude.ageMinutes -and $oldDashboardUsage.stale -and $oldDashboardUsage.ageMinutes -eq 48 -and
  $oldDashboardUsage.error -eq 'Codex is not signed in.' -and $dashboardState.usageRefreshing -is [bool])
$oldUsage = @{ claude = @{ stale = $true; fiveHour = 99 }; codex = @{ stale = $true; fiveHour = 100 } }
$usageAlertParams = @{ Jobs = @(); Projects = @(); Usage = $oldUsage; Mode = @{ codexOut = $true }; Config = $cfg; Samples = @{}; Now = [DateTimeOffset]::Now }
Check 'stale allowance raises no usage alerts' ('usage' -notin @(Get-CrewAlert @usageAlertParams).kind)
$oldUsage.codex.limitedUntil = (Get-Date).AddHours(1)
Check 'an active Codex marker still raises a usage alert with a stale reading' ('usage' -in @(Get-CrewAlert @usageAlertParams).kind)
Check 'dashboard detects stale running jobs and preserves queued jobs' (
  ($dashboardState.jobs | Where-Object { $_.id -eq 'prune-running' }).status -eq 'lost' -and
  ($dashboardState.jobs | Where-Object { $_.id -eq 'prune-queued' }).status -eq 'queued')
Check 'dashboard flags finished write jobs with a patch for review' (
  [bool]($dashboardState.jobs | Where-Object { $_.name -eq 'guard worktree' -and $_.needsReview }) -and
  -not ($dashboardState.jobs | Where-Object { $_.name -eq 'read test' -and $_.needsReview }))
$dashboardJob = $dashboardState.jobs | Where-Object { $_.name -eq 'read test' } | Select-Object -First 1
$originalRunsDir = $script:RunsDir
$originalCrewDir = $script:CrewDir
$originalDashboardCache = $script:DashboardCache
$boardRoot = Join-Path $crew 'board-test'
try {
  $script:CrewDir = $boardRoot
  $script:RunsDir = Join-Path $boardRoot 'runs'
  $null = [IO.Directory]::CreateDirectory($script:RunsDir)
  Copy-Item -LiteralPath (Join-Path $crew 'crew.json') -Destination (Join-Path $boardRoot 'crew.json')
  $boardNow = [DateTimeOffset]::Now
  $boardStamp = $boardNow.ToUnixTimeMilliseconds()
  for ($index = 0; $index -lt 200; $index++) {
    $jobKey = '0000-000000-{0:x4}' -f $index
    $dir = Join-Path $script:RunsDir $jobKey
    $null = [IO.Directory]::CreateDirectory($dir)
    $record = @{ id = $jobKey; name = "Crew board task $index"; provider = 'codex'; tier = 'standard'; mode = 'read'; status = 'done';
      started = $boardNow.AddMinutes(-10).ToString('o'); ended = $boardNow.AddMinutes(-8).ToString('o'); durationSec = 120 }
    if ($index -lt 3) {
      $record.status = @('running', 'starting', 'running')[$index]; $record.runnerPid = if ($index -lt 2) { $PID } else { 0 }
      $record.ended = $null; $record.durationSec = $null
      if ($index -eq 1) { $record.provider = 'ollama'; $record.tier = 'local' }
    } elseif ($index -lt 7) {
      $record.status = 'queued'; $record.started = $null; $record.ended = $null; $record.durationSec = $null
      $record.queuedAt = $boardNow.AddMinutes(-$index).ToString('o')
      $record.reason = @('job another is already editing this folder.', '1 Codex jobs are already running (limit 1).',
        'Codex hit its usage limit (reset: 01:10); requeued', '1 Codex jobs are already running (limit 1).')[$index - 3]
    }
    Write-CrewFileAtomic -Path (Join-Path $dir 'job.json') -Text ($record | ConvertTo-Json -Compress)
  }
  $null = [IO.Directory]::CreateDirectory((Join-Path $boardRoot 'telemetry'))
  $phaseFile = Join-Path $boardRoot "telemetry/events-$($boardNow.UtcDateTime.ToString('yyyyMMdd')).jsonl"
  $phaseLines = foreach ($phase in @(@{ ts = $boardStamp - 2000; name = 'routing' }, @{ ts = $boardStamp - 1000; name = 'prompt_build' })) {
    @{ ts = $phase.ts; name = $phase.name; type = 'phase.end'; jobId = '0000-000000-0000' } | ConvertTo-Json -Compress
  }
  Write-CrewFileAtomic -Path $phaseFile -Text ($phaseLines -join "`n")
  $null = Get-CrewDashboardState
  $boardTimer = [Diagnostics.Stopwatch]::StartNew()
  $board = Get-CrewDashboardState
  $boardTimer.Stop()
  Write-Output "dashboard state with 200 jobs built in $($boardTimer.ElapsedMilliseconds) ms"
  Check 'dashboard state projects 200 jobs in under 300 ms' ($board.jobs.Count -eq 200 -and $boardTimer.Elapsed.TotalMilliseconds -lt 300)
  $lane = $board.crew[0]; $localLane = $board.crew[1]
  Check 'crew lanes use configured slots and only include live active jobs' (
    $lane.provider -eq 'codex' -and $lane.slots -eq $board.limits.maxConcurrent -and ($lane.running -join ',') -eq '0000-000000-0000' -and -not $lane.starting.Count -and
    $localLane.provider -eq 'ollama' -and $localLane.slots -eq $board.limits.maxLocalConcurrent -and ($localLane.starting -join ',') -eq '0000-000000-0001')
  $byJob = @{}; foreach ($job in $board.jobs) { $byJob[$job.id] = $job }
  Check 'crew shows the step after the latest phase end and falls back when no phase is known' (
    $byJob['0000-000000-0000'].phase -eq 'worktree_create' -and $byJob['0000-000000-0000'].phaseStartedTs -eq $boardStamp - 1000 -and
    $byJob['0000-000000-0001'].phase -eq 'worker_run' -and $null -eq $byJob['0000-000000-0001'].phaseStartedTs)
  $slotJob = $byJob['0000-000000-0006']; $resetJob = $byJob['0000-000000-0005']; $repoJob = $byJob['0000-000000-0003']
  $boardMode = @{ codexOut = $false; mode = 'normal'; codexResets = $boardNow.AddHours(1).ToUnixTimeMilliseconds() }
  $queueLanes = @(Get-CrewDashboardLane -Jobs $board.jobs -Typical $board.typicalMs -Limits @{ maxConcurrent = 1; maxLocalConcurrent = 1 } -Mode $boardMode -NowTs $boardStamp -LocalUp $true)
  Check 'crew queue follows dispatch order, with provider-relative positions' (
    ($queueLanes[0].queued -join ',') -eq '0000-000000-0006,0000-000000-0005,0000-000000-0004,0000-000000-0003' -and
    $slotJob.queuePosition -eq 1 -and $resetJob.queuePosition -eq 2 -and $repoJob.queuePosition -eq 4)
  Check 'crew queue explains a slot, a Codex reset, and a repository lock' (
    $slotJob.waitingFor -eq 'slot' -and $resetJob.waitingFor -eq 'codex-reset' -and $repoJob.waitingFor -eq 'repository')
  $validEstimates = (
    $slotJob.expectedStartTs -eq $boardStamp + 60000 -and $byJob['0000-000000-0004'].expectedStartTs -eq $boardStamp + 180000 -and
    $resetJob.expectedStartTs -eq $boardNow.AddHours(1).ToUnixTimeMilliseconds() -and $null -eq $repoJob.expectedStartTs)
  $boardMode.codexResets = $boardStamp - 1
  $null = Get-CrewDashboardLane -Jobs $board.jobs -Typical $board.typicalMs -Limits $board.limits -Mode $boardMode -NowTs $boardStamp -LocalUp $true
  Check 'crew start estimates use the reset or slot timing and never point into the past' ($validEstimates -and $null -eq $resetJob.expectedStartTs)
} finally {
  $script:RunsDir = $originalRunsDir
  $script:CrewDir = $originalCrewDir
  $script:DashboardCache = $originalDashboardCache
}
$portFinder = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
try {
  $portFinder.Start()
  $dashboardPort = $portFinder.LocalEndpoint.Port
} finally { $portFinder.Stop() }
$dashboardUrl = "http://127.0.0.1:$dashboardPort"
$dashboardProcess = @{
  FilePath = Get-PwshPath
  ArgumentList = @('-NoProfile', '-File', ('"{0}"' -f $dashboard), '-Port', $dashboardPort)
  PassThru = $true
}
if ($IsWindows) { $dashboardProcess.WindowStyle = 'Hidden' }
$dashboardWeb = @{ NoProxy = $true; ConnectionTimeoutSeconds = 5; OperationTimeoutSeconds = 20; ErrorAction = 'Stop' }
$analyticsStart = [DateTimeOffset]::UtcNow.AddDays(-2)
$analyticsTs = $analyticsStart.ToUnixTimeMilliseconds()
$analyticsDay = $analyticsStart.ToString('yyyyMMdd')
$analyticsId = $analyticsStart.ToLocalTime().ToString('MMdd-HHmmss') + '-f003'
$prunedProject = (Get-CrewProjectModel @(@{ id = $analyticsId; repo = $originA }) -Register).jobs[$analyticsId]
$analyticsModel = 'fixture-dashboard-model'
$analyticsEvents = @(
  @{ ts = $analyticsTs; jobId = $analyticsId; type = 'job.started'; tier = 'hard'; provider = 'codex'; model = $analyticsModel },
  @{ ts = $analyticsTs + 500; jobId = $analyticsId; type = 'phase.end'; name = 'worker_run'; durationMs = 500 },
  @{ ts = $analyticsTs + 1000; jobId = $analyticsId; type = 'job.ended'; category = 'research'; totalMs = 1000;
    status = 'done'; queueWaitMs = 125; tokensPerSec = 20; tokens = 10; filesChanged = 2; brief = $marker; resultText = $marker; name = $marker },
  @{ ts = $analyticsTs + 2000; jobId = $analyticsId; type = 'job.reviewed'; result = 'accepted-with-fixes' },
  @{ ts = $analyticsTs; jobId = "$analyticsId-slow"; type = 'job.started'; tier = 'hard'; provider = 'codex'; model = $analyticsModel },
  @{ ts = $analyticsTs + 1000; jobId = "$analyticsId-slow"; type = 'job.ended'; totalMs = 1000; queueWaitMs = 40000 }
)
$analyticsSystem = @(0..300 | ForEach-Object { @{ ts = $analyticsTs + $_; cpuPct = 24; ramUsedMB = 128; ramTotalMB = 512;
  gpu = @{ utilPct = 12; vramUsedMB = 64; vramTotalMB = 256 }; name = $marker } })
$analyticsNetwork = @(0..300 | ForEach-Object { @{ ts = $analyticsTs + $_;
  endpoints = @(@{ host = 'dashboard.invalid'; ok = ($_ -lt 299); status = $(if ($_ -lt 299) { 200 } else { 404 }); ttfbMs = 120; error = $marker }); bandwidth = @{ mbps = 50 } } })
foreach ($stream in @{ events = $analyticsEvents; system = $analyticsSystem; network = $analyticsNetwork }.GetEnumerator()) {
  $lines = $stream.Value | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 5 }
  [IO.File]::AppendAllLines((Join-Path $telemetryDir "$($stream.Key)-$analyticsDay.jsonl"), [string[]]$lines)
}
Check 'applying patches is off unless crew.json turns it on' (-not (Test-CrewApplyEnabled (Read-CrewConfig)) -and (Test-CrewApplyEnabled ([pscustomobject]@{ controlRoom = @{ applyPatches = $true } })))
$applyConfig = Get-Content -LiteralPath (Join-Path $crew 'crew.json') -Raw | ConvertFrom-Json -AsHashtable
$applyConfig['controlRoom'] = @{ applyPatches = $true }
Write-CrewFileAtomic (Join-Path $crew 'crew.json') ($applyConfig | ConvertTo-Json -Depth 20)
$systemConfig = $env:GIT_CONFIG_SYSTEM
$env:GIT_CONFIG_SYSTEM = Join-Path $work 'review-system.gitconfig'
[IO.File]::WriteAllText($env:GIT_CONFIG_SYSTEM, '')
$server = Start-Process @dashboardProcess
try {
  $httpState = $null
  $deadline = (Get-Date).AddSeconds(40)
  do {
    try { $httpState = Invoke-RestMethod -Uri "$dashboardUrl/api/state" @dashboardWeb } catch { $httpError = $_.Exception.Message; Start-Sleep -Milliseconds 100 }
  } until ($httpState -or $server.HasExited -or (Get-Date) -ge $deadline)
  Check 'dashboard API serves jobs, usage and mode' ($httpState.jobs.Count -gt 0 -and $httpState.usage.claude.fiveHour -eq 64 -and [bool]$httpState.mode) "exited=$($server.HasExited) error=$httpError jobs=$($httpState.jobs.Count) claude=$($httpState.usage.claude.fiveHour) mode=$($httpState.mode)"
  if ($httpState) {
    $html = Invoke-WebRequest -Uri "$dashboardUrl/" @dashboardWeb
    Check 'dashboard serves the Control Room, current build and security headers' ($html.Content -match 'Control Room' -and $httpState.build -ceq (Get-CrewControlRoomBuild) -and
      $html.Headers['X-Content-Type-Options'] -contains 'nosniff' -and ($html.Headers['Content-Security-Policy'] -join '') -match "default-src 'none'")
    $post = Invoke-WebRequest -Uri "$dashboardUrl/api/state" -Method Post -Body 'ignored' -SkipHttpErrorCheck @dashboardWeb
    Check 'dashboard rejects POST' ($post.StatusCode -eq 405)
    $missing = Invoke-WebRequest -Uri "$dashboardUrl/missing" -SkipHttpErrorCheck @dashboardWeb
    Check 'dashboard returns 404 for unknown paths' ($missing.StatusCode -eq 404)
    $detail = Invoke-RestMethod -Uri "$dashboardUrl/api/state?job=$($dashboardJob.id)" -ResponseHeadersVariable detailHeaders @dashboardWeb
    Check 'dashboard loads brief and result for a known job' ($detail.detail.id -eq $dashboardJob.id -and $detail.detail.job.id -eq $dashboardJob.id -and
      [bool]$detail.detail.brief -and [bool]$detail.detail.result)
    Check 'dashboard state is not cached' ($detailHeaders['Cache-Control'] -contains 'no-store')
    $invalid = Invoke-RestMethod -Uri "$dashboardUrl/api/state?job=../x" @dashboardWeb
    Check 'dashboard does not return file content for traversal' ($null -eq $invalid.detail)
    $badHost = Invoke-WebRequest -Uri "$dashboardUrl/api/state" -Headers @{ Host = "127.0.0.1:0$dashboardPort" } -SkipHeaderValidation -SkipHttpErrorCheck @dashboardWeb
    Check 'dashboard returns 403 for a rejected Host header' ($badHost.StatusCode -eq 403) "$($badHost.StatusCode)"
    $foreignHost = Invoke-WebRequest -Uri "$dashboardUrl/api/state" -Headers @{ Host = "other.invalid:$dashboardPort" } -SkipHttpErrorCheck @dashboardWeb
    Check 'a foreign Host cannot read dashboard state' ($foreignHost.StatusCode -in 400, 403, 404) "$($foreignHost.StatusCode)"
    Check 'dashboard serves a strict content security policy' (($html.Headers['Content-Security-Policy'] -join '') -ceq "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
    $unlisted = Invoke-WebRequest -Uri "$dashboardUrl/app/unknown.js" -SkipHttpErrorCheck @dashboardWeb
    Check 'dashboard rejects unlisted assets' ($unlisted.StatusCode -eq 404)
    $postUri = "$dashboardUrl/api/alerts/dismiss"
    $appHeaders = @{ 'X-Crew-App' = '1'; Origin = $dashboardUrl }
    $refreshUri = "$dashboardUrl/api/usage/refresh"
    $refreshDenied = Invoke-WebRequest -Uri $refreshUri -Method Post -ContentType application/json -Headers @{ Origin = $dashboardUrl } -Body '{}' -SkipHttpErrorCheck @dashboardWeb
    $refreshReply = Invoke-RestMethod -Uri $refreshUri -Method Post -ContentType application/json -Headers $appHeaders -Body '{}' @dashboardWeb
    Check 'usage refresh requires the app header and returns started for authorized posts' ($refreshDenied.StatusCode -eq 403 -and $refreshReply.started -is [bool])
    $noHeader = Invoke-WebRequest -Uri $postUri -Method Post -ContentType application/json -Headers @{ Origin = $dashboardUrl } -Body '{}' -SkipHttpErrorCheck @dashboardWeb
    $foreign = Invoke-WebRequest -Uri $postUri -Method Post -ContentType application/json -Headers @{ 'X-Crew-App' = '1'; Origin = 'http://other.invalid' } -Body '{}' -SkipHttpErrorCheck @dashboardWeb
    $wrongType = Invoke-WebRequest -Uri $postUri -Method Post -ContentType text/plain -Headers $appHeaders -Body '{}' -SkipHttpErrorCheck @dashboardWeb
    $oversized = Invoke-WebRequest -Uri $postUri -Method Post -ContentType application/json -Headers $appHeaders -Body ('x' * (16KB + 1)) -SkipHttpErrorCheck @dashboardWeb
    Check 'project writes require both application and matching origin headers' ($noHeader.StatusCode -eq 403 -and $foreign.StatusCode -eq 403)
    Check 'project writes reject wrong media types and oversized bodies' ($wrongType.StatusCode -eq 415 -and $oversized.StatusCode -eq 413)
    $handler = [Net.Http.HttpClientHandler]::new(); $handler.UseProxy = $false
    $client = [Net.Http.HttpClient]::new($handler); $client.Timeout = [TimeSpan]::FromSeconds(5)
    $chunked = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, $postUri)
    try {
      $chunked.Headers.TransferEncodingChunked = $true
      foreach ($key in $appHeaders.Keys) { $null = $chunked.Headers.TryAddWithoutValidation($key, $appHeaders[$key]) }
      $chunked.Content = [Net.Http.StringContent]::new(('x' * (16KB + 1)), [Text.Encoding]::UTF8, 'application/json')
      $reply = $client.Send($chunked)
      try { Check 'project writes enforce the limit while reading a chunked body' ([int]$reply.StatusCode -eq 413) }
      finally { $reply.Dispose() }
    } finally { $chunked.Dispose(); $client.Dispose() }
    $projectUri = "$dashboardUrl/api/projects/$($dashboardJob.projectId)"
    $edit = Invoke-RestMethod -Uri $projectUri -Method Post -ContentType application/json -Headers $appHeaders -Body '{"name":"  Control Room test  "}' @dashboardWeb
    $resetView = Invoke-RestMethod -Uri $projectUri -Method Post -ContentType application/json -Headers $appHeaders -Body '{"name":null}' @dashboardWeb
    Check 'project writes return the updated project and reset to its default' ($edit.name -ceq 'Control Room test' -and 'name' -in $edit.overridden -and $resetView.name -ceq $resetView.defaults.name)
    $dateEdit = Invoke-WebRequest -Uri $projectUri -Method Post -ContentType application/json -Headers $appHeaders -Body '{"name":"2026-12-13T01:02:03Z"}' @dashboardWeb
    $dateState = (Invoke-WebRequest -Uri "$dashboardUrl/api/state" @dashboardWeb).Content | ConvertFrom-Json -DateKind String
    Check 'project writes accept an ISO date as literal text' (($dateEdit.Content | ConvertFrom-Json -DateKind String).name -ceq '2026-12-13T01:02:03Z' -and
      ($dateState.projects | Where-Object id -eq $dashboardJob.projectId).name -ceq '2026-12-13T01:02:03Z')
    $null = Invoke-RestMethod -Uri $projectUri -Method Post -ContentType application/json -Headers $appHeaders -Body '{"name":null}' @dashboardWeb
    $jobView = Invoke-RestMethod -Uri "$dashboardUrl/api/job?id=$($dashboardJob.id)" @dashboardWeb
    Check 'job API returns detail and analysis without a duplicate job' ($jobView.job.projectId -eq $dashboardJob.projectId -and $jobView.brief -and -not $jobView.analysis.PSObject.Properties['job'])
    $previewText = @('before preview', 'NAME_PASSWORD=example-value-923', 'TOKEN: another-value-923', ('password=' + "'quoted-value-923'"), 'tokens: 247211',
      'token = get_token()', 'const token = await read()', 'after preview') -join [char]10
    foreach ($previewFile in 'result.md', 'changes.patch', 'stderr.txt') { Write-CrewFileAtomic (Join-Path $previewJob.dir $previewFile) $previewText }
    $newline = [string][char]10
    $briefPreview = $previewText + $newline + ('b' * (19965 - $previewText.Length - 2)) + $newline + 'TOKEN=starts-before-boundary-923' + ('c' * 200) + $newline + ('d' * 200)
    Write-CrewFileAtomic (Join-Path $previewJob.dir 'brief.md') $briefPreview
    $logPath = Join-Path $previewJob.dir 'log.txt'
    Write-CrewFileAtomic $logPath ('discard-from-partial-line' + ('x' * 22000) + $newline + $previewText)
    $writer = [IO.File]::Open($logPath, 'Open', 'Write', 'Read')
    try { $preview = Invoke-RestMethod -Uri "$dashboardUrl/api/job?id=$($previewJob.id)" @dashboardWeb } finally { $writer.Dispose() }
    Check 'job API reads a log while its writer is still open' ($preview.log -match 'after preview')
    Check 'job API masks credential values in all previews and leaves surrounding text' (@(foreach ($part in $preview.brief, $preview.result, $preview.patch, $preview.log, $preview.errors) {
      if ($part -notmatch 'value-923' -and $part -match 'before preview' -and $part -match 'after preview' -and $part.Contains('tokens: 247211') -and $part.Contains('token = get_token()') -and $part.Contains('const token = await read()')) { $part }
    }).Count -eq 5)
    Check 'job API redacts before clipping and drops a partial tail line' ($preview.brief.Length -eq 20000 -and $preview.brief -match 'TOKEN=' -and $preview.brief -notmatch 'starts-before-boundary|cccccccc' -and $preview.log.StartsWith('before preview') -and $preview.log.Length -le 20000)
    $analyticsResponse = Invoke-WebRequest -Uri "$dashboardUrl/api/analytics?since=7d" @dashboardWeb
    $analytics = ConvertFrom-Json -InputObject $analyticsResponse.Content -AsHashtable
    $keys = 'since', 'generatedTs', 'project', 'daily', 'durations', 'phases', 'queueWait', 'tokensPerSec', 'system', 'jobMarkers', 'network', 'bandwidth', 'slowJobs', 'scorecard', 'members', 'reviews'
    Check 'dashboard analytics serves the complete JSON shape without caching or private text' (
      $analyticsResponse.StatusCode -eq 200 -and $analyticsResponse.Headers['Content-Type'] -match '^application/json' -and
      $analyticsResponse.Headers['Cache-Control'] -contains 'no-store' -and $analytics.Keys.Count -eq $keys.Count -and
      @($keys | Where-Object { -not $analytics.Contains($_) }).Count -eq 0 -and $analytics.since -eq '7d' -and
      $analytics.generatedTs -gt $analyticsTs -and $analyticsResponse.Content -notmatch [regex]::Escape($marker))
    $samples = ($analytics.network | Where-Object host -eq 'dashboard.invalid').samples
    Check 'network analytics mark an HTTP 404 reachable' (-not $samples[-1].ok -and $samples[-1].reachable)
    $analyticsChecks = @(
      [bool](@($analytics.durations | Where-Object { $_.tier -eq 'hard' -and $_.provider -eq 'codex' -and 1000 -in $_.values }).Count -eq 1)
      [bool]($analytics.phases.Count -le 30 -and ($analytics.phases.Count -eq 30 -or @($analytics.phases | Where-Object { $_.jobId -eq $analyticsId -and $_.phases.worker_run -eq 500 }).Count -eq 1))
      [bool](@($analytics.queueWait | Where-Object { $_.ts -eq $analyticsTs + 1000 -and $_.ms -eq 125 }).Count -eq 1)
      [bool](@($analytics.tokensPerSec | Where-Object { $_.model -eq $analyticsModel -and $_.median -eq 20 -and $_.samples -eq 1 }).Count -eq 1)
      [bool](@($analytics.jobMarkers | Where-Object jobId -eq $analyticsId).Count -eq 1)
      [bool](@($analytics.scorecard | Where-Object { $_.model -eq $analyticsModel -and $_.category -eq 'research' -and $_.jobs -eq 1 }).Count -eq 1)
      [bool](@($analytics.slowJobs | Where-Object { $_.jobId -eq "$analyticsId-slow" -and $_.totalMs -eq 41000 -and 'queue' -in $_.causes.rule }).Count -eq 1)
      [bool]($analytics.system.Count -eq 300 -and @($analytics.system | Where-Object gpuUtilPct -eq 12).Count -gt 0)
      [bool]($samples.Count -eq 300 -and $samples[0].ttfbMs -eq 120 -and -not $samples[-1].ok -and $analytics.bandwidth.Count -eq 300)
    )
    $failedParts = @(0..($analyticsChecks.Count - 1) | Where-Object { -not $analyticsChecks[$_] })
    Check 'dashboard analytics counts synthetic jobs and downsamples telemetry' (-not $failedParts.Count) "failed parts: $($failedParts -join ', ')"
    $cachedAnalytics = Invoke-WebRequest -Uri "$dashboardUrl/api/analytics?since=7d" @dashboardWeb
    Check 'dashboard reuses analytics for the same time window' ($cachedAnalytics.Content -ceq $analyticsResponse.Content)
    $short = Invoke-RestMethod -Uri "$dashboardUrl/api/analytics?since=24h" @dashboardWeb
    Check 'dashboard analytics time window excludes older samples' ($analyticsId -notin $short.jobMarkers.jobId -and 'dashboard.invalid' -notin $short.network.host)
    $scoped = Invoke-RestMethod -Uri "$dashboardUrl/api/analytics?since=7d&project=$($dashboardJob.projectId)" @dashboardWeb
    Check 'project analytics exclude jobs outside the project but retain computer data' ($scoped.project -eq $dashboardJob.projectId -and $analyticsId -notin $scoped.jobMarkers.jobId -and 'dashboard.invalid' -in $scoped.network.host)
    $events = Invoke-RestMethod -Uri "$dashboardUrl/api/events?since=7d&project=$prunedProject&job=$analyticsId&limit=1" @dashboardWeb
    $prunedAnalytics = Invoke-RestMethod -Uri "$dashboardUrl/api/analytics?since=7d&project=$prunedProject" @dashboardWeb
    Check 'events and analytics retain the project for a pruned run' ($events.total -eq 4 -and $events.truncated -and $events.events.Count -eq 1 -and $events.events[0].projectId -eq $prunedProject -and $events.events[0].type -eq 'job.reviewed' -and $analyticsId -in $prunedAnalytics.jobMarkers.jobId)
    $prunedMember = $prunedAnalytics.members | Where-Object model -eq $analyticsModel
    Check 'crew figures count a pruned run once and only in its project' ($prunedMember.tasks -eq 1 -and $prunedMember.done -eq 1 -and
      $prunedMember.tokens -eq 10 -and $prunedMember.workMs -eq 1000 -and $prunedMember.filesChanged -eq 2 -and $analyticsModel -notin $scoped.members.model)
    Check 'crew reviews follow the project and verdict time' ($prunedAnalytics.reviews.acceptedWithFixes -eq 1 -and
      $scoped.reviews.acceptedWithFixes -eq 0 -and $short.reviews.acceptedWithFixes -eq 0)
    foreach ($badSince in 'bogus', '0h', '91d', '2161h') {
      $badAnalytics = Invoke-WebRequest -Uri "$dashboardUrl/api/analytics?since=$badSince" -SkipHttpErrorCheck @dashboardWeb
      Check "dashboard analytics rejects since=$badSince" ($badAnalytics.StatusCode -eq 400 -and $badAnalytics.Content -eq 'Bad since')
    }
    $badAnalyticsHost = Invoke-WebRequest -Uri "$dashboardUrl/api/analytics?since=7d" -Headers @{ Host = "127.0.0.1:0$dashboardPort" } -SkipHeaderValidation -SkipHttpErrorCheck @dashboardWeb
    Check 'dashboard analytics returns 403 for a rejected Host header' ($badAnalyticsHost.StatusCode -eq 403) "$($badAnalyticsHost.StatusCode)"
    $foreignAnalytics = Invoke-WebRequest -Uri "$dashboardUrl/api/analytics?since=7d" -Headers @{ Host = "other.invalid:$dashboardPort" } -SkipHttpErrorCheck @dashboardWeb
    Check 'a foreign Host cannot read dashboard analytics' ($foreignAnalytics.StatusCode -in 400, 403, 404) "$($foreignAnalytics.StatusCode)"

    $reviewRepo = Join-Path $work 'dashboard-review'; $null = New-Item -ItemType Directory -Path $reviewRepo
    git -C $reviewRepo init -q -b main
    $reviewRepo = [IO.Path]::GetFullPath((& git -C $reviewRepo rev-parse --show-toplevel)) # Git resolves linked temp folders, as the runner records them.
    git -C $reviewRepo config core.autocrlf false
    git -C $reviewRepo remote add origin https://example.invalid/crew/review.git
    foreach ($name in 'first.txt', 'second.txt', 'unrelated.txt') { [IO.File]::WriteAllText((Join-Path $reviewRepo $name), "before`n") }
    git -C $reviewRepo add -- first.txt second.txt unrelated.txt
    git -C $reviewRepo commit -q -m base
    $reviewId = '1201-010101-acde'; $reviewFolder = Join-Path $script:RunsDir $reviewId
    $null = New-Item -ItemType Directory -Path $reviewFolder
    $reviewRecordPath = Join-Path $reviewFolder 'job.json'; $reviewPatchPath = Join-Path $reviewFolder 'changes.patch'
    $reviewRecord = @{ id = $reviewId; name = 'HTTP review'; status = 'done'; mode = 'write'; gitTop = $reviewRepo; repo = $reviewRepo;
      sourceBranch = 'main'; projectKey = Get-CrewProjectKey $reviewRepo; baseCommit = (& git -C $reviewRepo rev-parse HEAD); patch = 'ignored-path'; extra = 'keep me' }
    Write-CrewFileAtomic $reviewRecordPath ($reviewRecord | ConvertTo-Json)
    $null = Get-CrewProjectModel @($reviewRecord) -Register
    $reviewPatch = (@('first.txt', 'second.txt') | ForEach-Object { "diff --git a/$_ b/$_`n--- a/$_`n+++ b/$_`n@@ -1 +1 @@`n-before`n+after`n" }) -join ''
    Write-CrewFileAtomic $reviewPatchPath $reviewPatch
    $reviewUri = "$dashboardUrl/api/jobs/$reviewId"
    function Get-TestReviewCheck {
      $hash = Get-CrewReviewHash ([IO.File]::ReadAllBytes($reviewPatchPath))
      Invoke-RestMethod -Uri "$reviewUri/apply?patchHash=$hash" @dashboardWeb
    }
    function Invoke-TestReviewPost([string]$Route, $Body, [string]$Confirmation) {
      $headers = $appHeaders.Clone()
      if ($Route -eq 'apply' -and -not $PSBoundParameters.ContainsKey('Confirmation')) { $Confirmation = (Get-TestReviewCheck).confirmation }
      if ($Confirmation) { $headers['X-Crew-Review'] = $Confirmation }
      $reply = Invoke-WebRequest -Uri "$reviewUri/$Route" -Method Post -ContentType application/json -Headers $headers -Body ($Body | ConvertTo-Json -Compress) -SkipHttpErrorCheck @dashboardWeb
      return @{ status = [int]$reply.StatusCode; view = ($reply.Content | ConvertFrom-Json -AsHashtable) }
    }
    $forbiddenReview = Invoke-WebRequest -Uri "$reviewUri/verdict" -Method Post -ContentType application/json -Headers @{ Origin = $dashboardUrl } -Body '{}' -SkipHttpErrorCheck @dashboardWeb
    $forbiddenApply = Invoke-WebRequest -Uri "$reviewUri/apply" -Method Post -ContentType application/json -Headers @{ Origin = $dashboardUrl } -Body '{}' -SkipHttpErrorCheck @dashboardWeb
    Check 'verdict and apply POSTs reject a missing app header' ($forbiddenReview.StatusCode -eq 403 -and $forbiddenApply.StatusCode -eq 403)
    $reviewed = Invoke-TestReviewPost verdict @{ result = 'accepted'; reason = 'Reviewed locally'; testsPassed = $true }
    $savedReview = Get-Content -LiteralPath $reviewRecordPath -Raw | ConvertFrom-Json
    Check 'HTTP verdict returns the updated job and preserves other fields' ($reviewed.status -eq 200 -and $reviewed.view.job.verdict.testsPassed -and
      $savedReview.extra -eq 'keep me' -and $savedReview.verdict.reason -eq 'Reviewed locally' -and $savedReview.verdict.ts -gt 0)
    $badResult = Invoke-TestReviewPost verdict @{ result = 'maybe' }; $badType = Invoke-TestReviewPost verdict @{ result = 'rejected'; testsPassed = 'false' }
    $reviewRecord.status = 'running'; Write-CrewFileAtomic $reviewRecordPath ($reviewRecord | ConvertTo-Json)
    $activeReview = Invoke-TestReviewPost verdict @{ result = 'accepted' }
    Write-CrewFileAtomic $reviewRecordPath ($savedReview | ConvertTo-Json)
    Check 'HTTP verdict rejects invalid values and unfinished jobs' ($badResult.status -eq 400 -and $badType.status -eq 400 -and $activeReview.status -eq 409)
    $readyPatch = Get-TestReviewCheck
    Check 'patch check returns hash, branch and line counts from the fixed path' ($readyPatch.state -eq 'ready' -and $readyPatch.patchHash -match '^[0-9a-f]{64}$' -and
      $readyPatch.branch -eq 'main' -and $readyPatch.sourceBranch -eq 'main' -and $readyPatch.files.Count -eq 2 -and ($readyPatch.files.added | Measure-Object -Sum).Sum -eq 2)
    $applyRequest = @{ action = 'apply'; patchHash = $readyPatch.patchHash }
    $unseen = Invoke-RestMethod -Uri "$reviewUri/apply" @dashboardWeb
    Check 'a check without a preview hash cannot authorize apply' ($unseen.state -eq 'blocked' -and 'preview-changed' -in $unseen.blockers.code -and -not $unseen.confirmation)
    $noProbes = & {
      $seen = [Collections.Generic.List[string]]::new()
      function Get-CrewLocalProjectState([string]$Path) { $seen.Add($Path); return 'repo-missing' }
      $forged = $reviewRecord.Clone(); $forged.gitTop = Join-Path $work 'not-registered'
      $null = Get-CrewProjectModel @($forged)
      $invalid = Get-CrewReviewRepository $forged
      $forged.gitTop = $reviewRepo; $forged.projectKey = 'path:wrong'
      $null = Get-CrewProjectModel @($forged)
      $wrongKey = Get-CrewReviewRepository $forged
      $invalid -eq 'repo-changed' -and $wrongKey -eq 'repo-changed' -and -not $seen.Count
    }
    Check 'unregistered locations and mismatched project keys never probe the repository' ($noProbes -and -not (Test-CrewLocalProjectPath '//remote/repo') -and -not (Test-CrewLocalProjectPath 'relative'))
    if ($IsWindows) {
      Check 'device paths, UNC and reserved Windows names are rejected' (-not (@('\\?\C:\work', '\\.\C:\work', '\\server\share', 'C:\work\NUL.txt', 'C:\work\COM1 .txt') | Where-Object { Test-CrewLocalProjectPath $_ }))
    }
    $preview = Invoke-RestMethod -Uri "$dashboardUrl/api/job?id=$reviewId" @dashboardWeb
    Check 'the detail preview hash identifies the same UTF-8 bytes' ($preview.patch -ceq $reviewPatch -and -not $preview.patchTruncated -and $preview.patchHash -ceq $readyPatch.patchHash)
    $secondTicket = (Get-TestReviewCheck).confirmation
    $missing = Invoke-TestReviewPost apply $applyRequest -Confirmation ''
    $stale = Invoke-TestReviewPost apply $applyRequest -Confirmation $secondTicket
    Check 'tokens are random and a later repository action invalidates earlier checks' ($missing.status -eq 409 -and $stale.status -eq 409 -and $readyPatch.confirmation -and $secondTicket -cne $readyPatch.confirmation)
    $expired = & {
      $ticket = (Get-CrewReviewCheck (Get-CrewReviewRecord $reviewId) -PreviewHash $applyRequest.patchHash).view.confirmation
      $script:CrewReviewTokens[$ticket].expires = [Environment]::TickCount64 - 1
      Invoke-CrewReviewAction $reviewId 'apply' -Hash $readyPatch.patchHash -Confirmation $ticket
    }
    Check 'expired tokens cannot authorize a write' ($expired.status -eq 409 -and $expired.view.blockers.message -match 'expired')
    $longPatch = $reviewPatch + (' ' * 200001)
    Write-CrewFileAtomic $reviewPatchPath $longPatch
    $longPreview = Invoke-RestMethod -Uri "$dashboardUrl/api/job?id=$reviewId" @dashboardWeb
    $largeCheck = Get-TestReviewCheck
    Check 'shortened previews cannot authorize apply' ($longPreview.patchTruncated -and $longPreview.patchHash -ceq $largeCheck.patchHash -and
      'too-large' -in $largeCheck.blockers.code -and -not $largeCheck.confirmation)
    Write-CrewFileAtomic $reviewPatchPath $reviewPatch
    $filterResults = foreach ($scope in '--local', '--global', '--system') {
      git -C $reviewRepo config $scope filter.review.required true
      try { (Get-TestReviewCheck).blockers.message -match 'filter drivers' } finally { git -C $reviewRepo config $scope --unset filter.review.required }
    }
    Check 'unused drivers at every Git configuration scope block review' (@($filterResults).Count -eq 3 -and $false -notin $filterResults)
    $attributesPath = Join-Path $reviewRepo '.gitattributes'
    [IO.File]::WriteAllText($attributesPath, "first.txt -filter`n")
    try { $unsetFilter = Get-TestReviewCheck } finally { [IO.File]::Delete($attributesPath) }
    Check 'even an explicitly unset filter attribute blocks review' ($unsetFilter.state -eq 'blocked' -and $unsetFilter.blockers.message -match 'filter attribute')
    $aliasBlocked = try { Assert-CrewReviewInventory $reviewRepo @('FIRST.txt'); $false } catch [IO.InvalidDataException] { $_.Exception.Message -match 'case or Unicode' }
    git -C $reviewRepo update-index --add --cacheinfo "100644,$(& git -C $reviewRepo rev-parse HEAD:first.txt),caf$([char]0xe9).txt"
    try {
      $indexAlias = try { Assert-CrewReviewInventory $reviewRepo @("cafe$([char]0x301).txt"); $false } catch [IO.InvalidDataException] { $_.Exception.Message -match 'Git index' }
    } finally { git -C $reviewRepo restore --staged -- 'café.txt' }
    Check 'disk and index spelling must agree, including normalization' ($aliasBlocked -and $indexAlias)
    $tooMany = try { Assert-CrewReviewInventory $reviewRepo (@('missing') * 301); $false } catch [IO.InvalidDataException] { $_.Exception.Message -match '300' }
    $bigFile = Join-Path $reviewRepo 'oversize'; $writer = [IO.File]::Create($bigFile)
    try { $writer.SetLength(64MB + 1) } finally { $writer.Dispose() }
    try { $tooBig = try { Assert-CrewReviewInventory $reviewRepo @('oversize'); $false } catch [IO.InvalidDataException] { $_.Exception.Message -match '64 MiB' } }
    finally { [IO.File]::Delete($bigFile) }
    $writer = [IO.File]::Create($bigFile)
    try { $writer.SetLength(32MB + 1) } finally { $writer.Dispose() }
    try { $growthBlocked = try { Assert-CrewReviewInventory $reviewRepo @('oversize') -MayGrow; $false } catch [IO.InvalidDataException] { $_.Exception.Message -match '64 MiB' } }
    finally { [IO.File]::Delete($bigFile) }
    Check 'the possible line ending expansion is budgeted before any copies' $growthBlocked
    $tooSlow = & { $reviewDeadline = [Environment]::TickCount64 - 1; try { $null = Get-CrewReviewTime; $false } catch [TimeoutException] { $true } }
    Check 'file, content and time budgets refuse excess work' ($tooMany -and $tooBig -and $tooSlow)
    if ($IsWindows) {
      $target = Join-Path $reviewRepo 'first.txt'
      [IO.File]::WriteAllText("${target}:review", 'fixture')
      try { $streamCheck = Get-TestReviewCheck } finally { Remove-Item -LiteralPath $target -Stream review }
      Check 'alternate data streams block apply' ($streamCheck.state -eq 'blocked' -and $streamCheck.blockers.message -match 'alternate data streams')
      $originalAcl = Get-Acl -LiteralPath $target; $acl = Get-Acl -LiteralPath $target
      $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User, 'Read', 'Allow'))
      try { Set-Acl -LiteralPath $target -AclObject $acl; $aclCheck = Get-TestReviewCheck } finally { Set-Acl -LiteralPath $target -AclObject $originalAcl }
      Check 'explicit file access rules block apply' ($aclCheck.state -eq 'blocked' -and $aclCheck.blockers.message -match 'explicit access rules')
    }
    [IO.File]::WriteAllText((Join-Path $reviewRepo 'first.txt'), "dirty`n")
    $dirtyReview = Invoke-TestReviewPost apply $applyRequest
    Check 'apply refuses a dirty target file' ($dirtyReview.status -eq 409 -and 'dirty' -in $dirtyReview.view.blockers.code)
    [IO.File]::WriteAllText((Join-Path $reviewRepo 'first.txt'), "before`n")
    [IO.File]::WriteAllText((Join-Path $reviewRepo 'unrelated.txt'), "unrelated edit`n")
    Write-CrewFileAtomic $reviewPatchPath ($reviewPatch.Replace('+after', '+different'))
    $mismatch = Invoke-RestMethod -Uri "$reviewUri/apply?patchHash=$($preview.patchHash)" @dashboardWeb
    Check 'a stale preview cannot issue an apply confirmation' ('preview-changed' -in $mismatch.blockers.code -and -not $mismatch.confirmation)
    $changedPatch = Invoke-TestReviewPost apply $applyRequest
    Check 'apply refuses a changed patch hash' ($changedPatch.status -eq 409 -and $changedPatch.view.patchHash -ne $applyRequest.patchHash)
    Write-CrewFileAtomic $reviewPatchPath $reviewPatch
    $appliedReview = Invoke-TestReviewPost apply $applyRequest
    Check 'apply leaves unstaged edits and does not block or overwrite unrelated dirt' ($appliedReview.status -eq 200 -and $appliedReview.view.state -eq 'applied' -and
      $appliedReview.view.canUndo -and (-not (& git -C $reviewRepo diff --cached --name-only)) -and
      (& git -C $reviewRepo diff --name-only).Count -eq 3 -and [IO.File]::ReadAllText((Join-Path $reviewRepo 'unrelated.txt')) -ceq "unrelated edit`n")
    git -C $reviewRepo add -- first.txt
    $stagedUndo = Invoke-TestReviewPost apply @{ action = 'undo'; patchHash = $applyRequest.patchHash }
    Check 'undo refuses currently staged changes in patch files' ($stagedUndo.status -eq 409 -and 'dirty' -in $stagedUndo.view.blockers.code)
    git -C $reviewRepo restore --staged -- first.txt
    $undoReview = Invoke-TestReviewPost apply @{ action = 'undo'; patchHash = $applyRequest.patchHash }
    Check 'undo restores all patch files without staging them' ($undoReview.status -eq 200 -and
      [IO.File]::ReadAllText((Join-Path $reviewRepo 'first.txt')) -ceq "before`n" -and [IO.File]::ReadAllText((Join-Path $reviewRepo 'second.txt')) -ceq "before`n" -and
      (-not (& git -C $reviewRepo diff --cached --name-only)))
    Write-CrewFileAtomic $reviewPatchPath ($reviewPatch.Replace('+after', ('+token = "' + 'fixture-not-a-real-secret"')))
    $secretReview = Invoke-RestMethod -Uri "$reviewUri/apply" @dashboardWeb
    $secretApply = Invoke-TestReviewPost apply @{ action = 'apply'; patchHash = $secretReview.patchHash }
    Check 'apply check and POST block newly added secret-like text' ($secretReview.state -eq 'blocked' -and $secretApply.status -eq 409 -and
      'secret' -in $secretReview.blockers.code -and 'secret' -in $secretApply.view.blockers.code)
    Write-CrewFileAtomic $reviewPatchPath $reviewPatch
    git -C $reviewRepo remote set-url origin https://example.invalid/crew/replacement.git
    $wrongOrigin = Invoke-TestReviewPost apply $applyRequest
    git -C $reviewRepo remote set-url origin https://example.invalid/crew/review.git
    $otherReviewRepo = Join-Path $work 'dashboard-review-replacement'; $originalReviewGit = Join-Path $reviewRepo '.git-original'
    $null = New-Item -ItemType Directory -Path $otherReviewRepo
    git -C $otherReviewRepo init -q -b main
    git -C $otherReviewRepo remote add origin https://example.invalid/crew/review.git
    $reviewGit = [IO.Path]::GetFullPath((Join-Path $reviewRepo '.git')); $replacementGit = [IO.Path]::GetFullPath((Join-Path $otherReviewRepo '.git'))
    if ([IO.Path]::GetDirectoryName($reviewGit) -cne $reviewRepo -or [IO.Path]::GetDirectoryName($replacementGit) -cne $otherReviewRepo -or
        [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($originalReviewGit)) -cne $reviewRepo) { throw 'Unexpected review fixture path' }
    Move-Item -LiteralPath $reviewGit -Destination $originalReviewGit
    try {
      Move-Item -LiteralPath $replacementGit -Destination $reviewGit
      $wrongRepo = Invoke-TestReviewPost apply $applyRequest
    } finally {
      if (Test-Path -LiteralPath $reviewGit) { Move-Item -LiteralPath $reviewGit -Destination $replacementGit }
      Move-Item -LiteralPath $originalReviewGit -Destination $reviewGit
    }
    Check 'apply refuses a changed origin or a replacement repository at the same path' ($wrongOrigin.status -eq 409 -and 'repo-changed' -in $wrongOrigin.view.blockers.code -and
      $wrongRepo.status -eq 409 -and 'repo-changed' -in $wrongRepo.view.blockers.code)
    foreach ($unsafe in @(
      @{ label = 'parent traversal'; patch = $reviewPatch.Replace('first.txt', '../first.txt') },
      @{ label = 'Git metadata'; patch = $reviewPatch.Replace('first.txt', '.git/config') },
      @{ label = 'symlink mode'; patch = "diff --git a/link b/link`nnew file mode 120000`n--- /dev/null`n+++ b/link`n@@ -0,0 +1 @@`n+first.txt`n" })) {
      Write-CrewFileAtomic $reviewPatchPath $unsafe.patch
      $unsafeReview = Invoke-RestMethod -Uri "$reviewUri/apply" @dashboardWeb
      $unsafeApply = Invoke-TestReviewPost apply @{ action = 'apply'; patchHash = $unsafeReview.patchHash }
      Check "apply check and POST block $($unsafe.label)" ($unsafeReview.state -eq 'blocked' -and $unsafeApply.status -eq 409 -and
        'does-not-fit' -in $unsafeReview.blockers.code -and 'does-not-fit' -in $unsafeApply.view.blockers.code)
    }
    Write-CrewFileAtomic $reviewPatchPath $reviewPatch
    $failedReview = & {
      $realReviewGit = ${function:Invoke-CrewReviewGit}
      function Invoke-CrewReviewGit([string]$Folder, [string[]]$Arguments, [byte[]]$Patch, [switch]$Isolated, [scriptblock]$BeforeInput) {
        if ($Folder -eq $reviewRepo -and $BeforeInput) {
          [IO.File]::WriteAllText((Join-Path $Folder 'first.txt'), "after`n")
          return @{ code = 1; text = '' }
        }
        & $realReviewGit -Folder $Folder -Arguments $Arguments -Patch $Patch -Isolated:$Isolated -BeforeInput $BeforeInput
      }
      $ticket = (Get-CrewReviewCheck (Get-CrewReviewRecord $reviewId) -PreviewHash $applyRequest.patchHash).view.confirmation
      Invoke-CrewReviewAction $reviewId 'apply' -Hash $applyRequest.patchHash -Confirmation $ticket
    }
    $reviewJournal = Join-Path $reviewFolder 'apply-journal'
    Check 'a simulated partial write restores every file and retires the journal' ($failedReview.status -eq 409 -and $failedReview.view.blockers.message -match 'restored and verified' -and
      (-not (Test-Path -LiteralPath $reviewJournal)) -and [IO.File]::ReadAllText((Join-Path $reviewRepo 'first.txt')) -ceq "before`n" -and
      [IO.File]::ReadAllText((Join-Path $reviewRepo 'second.txt')) -ceq "before`n")
    $raced = & {
      $fault = @{ written = $false }; $realReviewGit = ${function:Invoke-CrewReviewGit}
      function Invoke-CrewReviewGit([string]$Folder, [string[]]$Arguments, [byte[]]$Patch, [switch]$Isolated, [scriptblock]$BeforeInput) {
        if ($Folder -ceq $reviewRepo -and $BeforeInput) {
          [IO.File]::WriteAllText((Join-Path $Folder 'first.txt'), "after`n")
          [IO.File]::WriteAllText((Join-Path $Folder 'second.txt'), "user edit`n")
          $fault.written = $true; return @{ code = 0; text = '' }
        }
        if ($fault.written -and $Arguments[0] -ceq 'symbolic-ref') { return @{ code = 0; text = "other`n" } }
        & $realReviewGit -Folder $Folder -Arguments $Arguments -Patch $Patch -Isolated:$Isolated -BeforeInput $BeforeInput
      }
      $ticket = (Get-CrewReviewCheck (Get-CrewReviewRecord $reviewId) -PreviewHash $applyRequest.patchHash).view.confirmation
      Invoke-CrewReviewAction $reviewId 'apply' -Hash $applyRequest.patchHash -Confirmation $ticket
    }
    Check 'a branch change after the write fails and restores only attributable edits' ($raced.status -eq 409 -and $raced.view.blockers.message -match 'checkout changed' -and
      $raced.view.conflicts[0].path -ceq 'second.txt' -and [IO.File]::Exists($raced.view.conflicts[0].savedCopy) -and [IO.Directory]::Exists($reviewJournal) -and
      [IO.File]::ReadAllText((Join-Path $reviewRepo 'first.txt')) -ceq "before`n" -and [IO.File]::ReadAllText((Join-Path $reviewRepo 'second.txt')) -ceq "user edit`n")
    $recoveryView = Invoke-RestMethod -Uri "$reviewUri/apply" @dashboardWeb
    $recoveryBlock = Invoke-TestReviewPost apply $applyRequest
    Check 'an interrupted journal advertises recovery and blocks apply' ($recoveryView.state -eq 'recovery' -and $recoveryView.canRecover -and
      $recoveryBlock.status -eq 409 -and $recoveryBlock.view.state -eq 'recovery')
    $recovered = Invoke-TestReviewPost apply @{ action = 'recover'; patchHash = $applyRequest.patchHash }
    Check 'recover restores safe files and leaves later edits with their saved copies' ($recovered.status -eq 409 -and $recovered.view.state -eq 'recovery' -and
      $recovered.view.conflicts[0].path -eq 'second.txt' -and (Test-Path -LiteralPath $recovered.view.conflicts[0].savedCopy) -and
      [IO.File]::ReadAllText((Join-Path $reviewRepo 'first.txt')) -ceq "before`n" -and [IO.File]::ReadAllText((Join-Path $reviewRepo 'second.txt')) -ceq "user edit`n")
    $secondTarget = Join-Path $reviewRepo 'second.txt'
    [IO.File]::Delete($secondTarget); $null = [IO.Directory]::CreateDirectory($secondTarget)
    try {
      $unsafeRecovery = Invoke-TestReviewPost apply @{ action = 'recover'; patchHash = $applyRequest.patchHash }
      Check 'a changed file type is left alone and reported with its saved copy' ($unsafeRecovery.status -eq 409 -and
        $unsafeRecovery.view.conflicts[0].path -ceq 'second.txt' -and [IO.File]::Exists($unsafeRecovery.view.conflicts[0].savedCopy) -and [IO.Directory]::Exists($secondTarget))
    } finally { [IO.Directory]::Delete($secondTarget) }
    [IO.File]::WriteAllText((Join-Path $reviewRepo 'second.txt'), "before`n")
    $syncFailure = & {
      function Sync-CrewReviewRestore { throw [IO.IOException]::new('fixture sync failure') }
      $ticket = (Get-CrewReviewCheck (Get-CrewReviewRecord $reviewId)).view.confirmation
      Invoke-CrewReviewAction $reviewId 'recover' -Hash $applyRequest.patchHash -Confirmation $ticket
    }
    Check 'a failed durability barrier preserves the journal' ($syncFailure.status -eq 409 -and [IO.Directory]::Exists($reviewJournal))
    $completedRecovery = Invoke-TestReviewPost apply @{ action = 'recover'; patchHash = $applyRequest.patchHash }
    Check 'verified recovery retires the journal after conflicts are resolved' ($completedRecovery.status -eq 200 -and $completedRecovery.view.state -eq 'ready' -and
      -not (Test-Path -LiteralPath $reviewJournal) -and (Get-Content -LiteralPath $reviewRecordPath -Raw | ConvertFrom-Json).applied.action -eq 'recover')

    # A realistic change: Windows line endings, an LF-only file, a deletion, new files, a space and brackets in names.
    git -C $reviewRepo config core.autocrlf true
    [IO.File]::WriteAllText((Join-Path $reviewRepo '.gitattributes'), "*.sh text eol=lf`n")
    [IO.File]::WriteAllText((Join-Path $reviewRepo 'windows.txt'), "one`r`ntwo`r`nthree`r`n"); [IO.File]::WriteAllText((Join-Path $reviewRepo 'unix.sh'), "one`ntwo`n")
    git -C $reviewRepo add -A 2>$null; git -C $reviewRepo commit -q -m 'mixed line endings'
    $mixedTree = Join-Path $work 'dashboard-review-tree'
    git -C $reviewRepo worktree add -q --detach $mixedTree 2>$null
    [IO.File]::WriteAllText((Join-Path $mixedTree 'windows.txt'), "one`r`nchanged`r`nthree`r`nfour`r`n"); [IO.File]::WriteAllText((Join-Path $mixedTree 'unix.sh'), "one`nchanged`n")
    Remove-Item -LiteralPath (Join-Path $mixedTree 'second.txt')
    $null = [IO.Directory]::CreateDirectory((Join-Path $mixedTree 'app' '[locale]'))
    [IO.File]::WriteAllText((Join-Path $mixedTree 'app' '[locale]' 'new page.txt'), "new`r`n")
    foreach ($name in 'café.txt', 'Keys') { [IO.File]::WriteAllText((Join-Path $mixedTree $name), "new`n") }
    git -C $mixedTree add -A 2>$null
    git -C $mixedTree -c core.quotePath=true diff --cached --no-color "--output=$reviewPatchPath"
    git -C $reviewRepo worktree remove --force $mixedTree
    $mixedRecord = Get-Content -LiteralPath $reviewRecordPath -Raw | ConvertFrom-Json; $mixedRecord.baseCommit = & git -C $reviewRepo rev-parse HEAD
    Write-CrewFileAtomic $reviewRecordPath ($mixedRecord | ConvertTo-Json -Depth 20)
    $mixedFiles = 'windows.txt', 'unix.sh', 'second.txt'
    $mixedBefore = $mixedFiles | ForEach-Object { (Get-FileHash -LiteralPath (Join-Path $reviewRepo $_)).Hash }
    $mixedCheck = Get-TestReviewCheck
    $mixedApply = Invoke-TestReviewPost apply @{ action = 'apply'; patchHash = $mixedCheck.patchHash }
    Check 'apply handles several files, mixed line endings, deletions and unusual names' ($mixedApply.status -eq 200 -and $mixedApply.view.state -eq 'applied' -and
      [IO.File]::ReadAllText((Join-Path $reviewRepo 'windows.txt')) -ceq "one`r`nchanged`r`nthree`r`nfour`r`n" -and [IO.File]::ReadAllText((Join-Path $reviewRepo 'unix.sh')) -ceq "one`nchanged`n" -and
      -not (Test-Path -LiteralPath (Join-Path $reviewRepo 'second.txt')) -and (Test-Path -LiteralPath (Join-Path $reviewRepo 'app' '[locale]' 'new page.txt'))) ($mixedApply.view | ConvertTo-Json -Depth 5 -Compress)
    $mixedUndo = Invoke-TestReviewPost apply @{ action = 'undo'; patchHash = $mixedCheck.patchHash }
    Check 'quoted UTF-8 paths and a file named Keys round trip through apply and undo' ($mixedApply.status -eq 200 -and 'café.txt' -cin $mixedCheck.files.path -and 'Keys' -cin $mixedCheck.files.path -and
      $mixedUndo.status -eq 200 -and -not [IO.File]::Exists((Join-Path $reviewRepo 'Keys')) -and -not [IO.File]::Exists((Join-Path $reviewRepo 'café.txt')))
    $mixedAfter = $mixedFiles | ForEach-Object { (Get-FileHash -LiteralPath (Join-Path $reviewRepo $_)).Hash }
    Check 'undo restores that change byte for byte' ($mixedUndo.status -eq 200 -and "$mixedBefore" -ceq "$mixedAfter" -and -not (& git -C $reviewRepo status --porcelain)) ($mixedUndo.view | ConvertTo-Json -Depth 5 -Compress)
  }
} catch {
  Check 'dashboard HTTP checks complete' $false $_.Exception.Message
} finally {
  if (-not $server.HasExited) { $server.Kill(); $server.WaitForExit() }
  $env:GIT_CONFIG_SYSTEM = $systemConfig
  $server.Dispose()
}
$takenPort = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
try {
  $takenPort.Start()
  $appOutput = & (Get-PwshPath) -NoProfile -File (Join-Path $crew 'crew.ps1') app -Port $takenPort.LocalEndpoint.Port -NoWindow 2>&1 | Out-String
  Check 'crew app reports an occupied port without starting another process' ($LASTEXITCODE -eq 1 -and $appOutput -match 'already in use') $appOutput
} finally { $takenPort.Stop() }
$dashboardProcess.ArgumentList += @('-BindAddress', '0.0.0.0')
$server = Start-Process @dashboardProcess
try {
  $exited = $server.WaitForExit(5000)
  $probe = [Net.Sockets.TcpClient]::new()
  try {
    $connected = $probe.ConnectAsync('127.0.0.1', $dashboardPort).Wait(1000) -and $probe.Connected
  } catch { $connected = $false }
  finally { $probe.Dispose() }
  Check 'dashboard refuses a non-loopback bind without listening' ($exited -and $server.ExitCode -eq 4 -and -not $connected)
} finally {
  if (-not $server.HasExited) { $server.Kill(); $server.WaitForExit() }
  $server.Dispose()
}

}

. Invoke-TestSection -SectionName 'verdicts and analytics' -SectionBody {
$analyze = Join-Path $crew 'crew-analyze.ps1'
$fixtureTime = [DateTimeOffset]::UtcNow.AddHours(-14)
$privateName = 'fixture-private-name-724'; $privateReason = 'fixture-private-verdict-724'
function Add-TestAnalyticsEvent([string]$Stream, $Entry, [long]$Timestamp) {
  $Entry.ts = $Timestamp
  $day = [DateTimeOffset]::FromUnixTimeMilliseconds($Timestamp).ToString('yyyyMMdd')
  $line = ($Entry | ConvertTo-Json -Depth 8 -Compress) + [char]10
  [IO.File]::AppendAllText((Join-Path $telemetryDir "$Stream-$day.jsonl"), $line)
}
function New-TestAnalyticsJob([string]$Id, [string]$Model, [string]$Tier, [long]$Total, [long]$Start,
  [hashtable]$Fields = @{}, [hashtable]$Phases = @{}, [hashtable]$EventFields = @{}) {
  $provider = if ($Tier -in 'local', 'local-plus') { 'ollama' } else { 'codex' }
  $record = @{
    id = $Id; name = $privateName; repo = $privateName; session = $privateName; reason = $privateReason
    model = $Model; tier = $Tier; category = 'summary'; status = 'done'; provider = $provider
    started = [DateTimeOffset]::FromUnixTimeMilliseconds($Start).ToString('o')
    ended = [DateTimeOffset]::FromUnixTimeMilliseconds($Start + $Total).ToString('o')
    telemetry = @{ totalMs = $Total; phases = $Phases }
  }
  foreach ($key in $Fields.Keys) { $record[$key] = $Fields[$key] }
  $folder = Join-Path $script:RunsDir $Id
  $null = [IO.Directory]::CreateDirectory($folder)
  [IO.File]::WriteAllText((Join-Path $folder 'job.json'), ($record | ConvertTo-Json -Depth 8))
  Add-TestAnalyticsEvent -Stream 'events' -Entry @{ type = 'job.started'; jobId = $Id; model = $Model; provider = $provider; tier = $Tier } -Timestamp $Start
  if ($Phases.worker_run) {
    Add-TestAnalyticsEvent -Stream 'events' -Entry @{ type = 'phase.end'; jobId = $Id; name = 'worker_run'; durationMs = $Phases.worker_run } -Timestamp ($Start + $Phases.worker_run)
  }
  Add-TestAnalyticsEvent -Stream 'events' -Entry (@{ type = 'job.ended'; jobId = $Id; totalMs = $Total; name = $privateName; reason = $privateReason } + $EventFields) -Timestamp ($Start + $Total)
}

for ($sample = 0; $sample -lt 24; $sample++) {
  New-TestAnalyticsJob -Id "fixture-fast-$sample" -Model 'fixture-speed' -Tier 'review' -Total 1000 -Start ($fixtureTime.ToUnixTimeMilliseconds()) -Fields @{} -Phases @{} -EventFields @{ tokensPerSec = 100 }
}
$expectedCauses = @{
  'fixture-queue' = @('queue'); 'fixture-gpu' = @('gpu-spill'); 'fixture-model' = @('slow-model', 'throttling', 'battery')
  'fixture-network' = @('network'); 'fixture-lock' = @('contention'); 'fixture-other-gpu' = @(); 'fixture-http-401' = @()
}
$offset = 0
foreach ($id in $expectedCauses.Keys | Sort-Object) {
  $offset += 40
  $start = $fixtureTime.AddMinutes($offset).ToUnixTimeMilliseconds()
  $phases = @{ worker_run = 80000 }; $eventFields = @{ tokensPerSec = 100 }
  switch ($id) {
    'fixture-queue' {
      $eventFields.queueWaitMs = 130000
      Add-TestAnalyticsEvent -Stream 'events' -Entry @{ type = 'job.queued'; jobId = $id; reason = 'codex_limit' } -Timestamp ($start - 70000)
    }
    'fixture-gpu' { $eventFields.ollamaPsAfter = @(@{ name = 'fixture-speed'; sizeMB = 20; vramMB = 10 }) }
    'fixture-other-gpu' {
      $eventFields.ollamaPsAfter = @(@{ name = 'fixture-speed'; sizeMB = 10; vramMB = 10 }, @{ name = 'other-model'; sizeMB = 20; vramMB = 10 })
      $eventFields.queueWaitMs = 120000
    }
    'fixture-model' {
      $eventFields.tokensPerSec = 10
      Add-TestAnalyticsEvent -Stream 'system' -Entry @{ gpu = @{ tempC = 83 }; power = @{ onAC = $false; plan = $privateName } } -Timestamp ($start + 10000)
    }
    'fixture-network' {
      Add-TestAnalyticsEvent -Stream 'network' -Entry @{ endpoints = @(@{ host = 'api.openai.com'; ok = $false; error = 'http_status'; status = 503 }) } -Timestamp ($start - 10000)
    }
    'fixture-http-401' {
      Add-TestAnalyticsEvent -Stream 'network' -Entry @{ endpoints = @(@{ host = 'api.openai.com'; ok = $false; error = 'http_status'; status = 401 }) } -Timestamp ($start - 10000)
    }
    'fixture-lock' { $phases.lock_wait = 25000 }
  }
  New-TestAnalyticsJob -Id $id -Model 'fixture-speed' -Tier 'review' -Total 120000 -Start $start -Fields @{} -Phases $phases -EventFields $eventFields
  if ($id -eq 'fixture-lock') { Add-TestAnalyticsEvent -Stream 'events' -Entry @{ type = 'job.queued'; jobId = $id; reason = 'slots' } -Timestamp ($start + 100) }
}
$summary = pwsh -NoProfile -File $analyze -Since 36h -Json | ConvertFrom-Json -AsHashtable -ErrorAction Stop
foreach ($id in $expectedCauses.Keys) {
  $found = $summary.slowest | Where-Object id -eq $id
  Check "analyzer identifies causes for $id" ($null -ne $found -and ($found.causes.rule -join ',') -eq ($expectedCauses[$id] -join ','))
}
. (Join-Path $crew 'crew-analyze-lib.ps1')
$fixtureRows = @(Get-CrewAnalyticsJob @(Read-CrewAnalyticsStream 'events'))
$memberRecords = @(
  @{ id = 'crew-old'; model = 'cloud'; tier = 'hard'; status = 'done'; started = 1200; ended = 2000; durationSec = 0.8; tokens = 100; verdict = @{ result = 'accepted' } },
  @{ id = 'crew-timeout'; provider = 'ollama'; model = 'local'; tier = 'local'; status = 'timeout'; started = 1200; ended = 2200; durationSec = 1; tokens = 25 },
  @{ id = 'crew-failed'; provider = 'ollama'; model = 'local'; tier = 'local'; status = 'failed'; started = 1200; ended = 1800; durationSec = 0.6; tokens = 15 },
  @{ id = 'crew-lost'; provider = 'ollama'; model = 'local'; tier = 'local'; status = 'running'; started = 1500 },
  @{ id = 'crew-running'; provider = 'ollama'; model = 'local'; tier = 'local'; status = 'running'; started = 2500; runnerPid = [Environment]::ProcessId },
  @{ id = 'crew-queued'; provider = 'ollama'; model = 'local'; tier = 'local'; status = 'queued'; queuedAt = 1500 }
)
$memberRows = @(Get-CrewAnalyticsJob @() $memberRecords)
$figures = @(Get-CrewMemberFigure -Jobs $memberRows -Records $memberRecords -Cutoff 1000 -Now 3000)
$cloudFigure = $figures | Where-Object { $_.provider -eq 'codex' -and $_.tier -eq 'hard' }
$localFigure = $figures | Where-Object { $_.provider -eq 'ollama' -and $_.tier -eq 'local' }
Check 'crew members group by provider, model and tier and default old jobs to Codex' ($figures.Count -eq 2 -and
  $cloudFigure.model -eq 'cloud' -and $cloudFigure.tasks -eq 1 -and $cloudFigure.accepted -eq 1 -and $localFigure.model -eq 'local')
Check 'crew members group failed, timed-out and stale running jobs and include active jobs' ($localFigure.tasks -eq 5 -and
  $localFigure.failed -eq 3 -and $localFigure.running -eq 1 -and $localFigure.queued -eq 1)
Check 'crew members sum tokens and work time and report typical time' ($cloudFigure.tokens -eq 100 -and $cloudFigure.workMs -eq 800 -and
  $localFigure.tokens -eq 40 -and $localFigure.workMs -eq 2100 -and $localFigure.medianMs -eq 600)
Check 'summary reports timing and requeue rate' ($summary.tiers.review.median -eq 1000 -and $summary.tiers.review.p90 -gt 1000 -and $summary.requeueRate -gt 0)
Check 'only queues after a start count as requeues' (-not ($fixtureRows | Where-Object id -eq 'fixture-queue').requeued -and
  ($fixtureRows | Where-Object id -eq 'fixture-lock').requeued)
$detail = pwsh -NoProfile -File $analyze -Job fixture-model -Json | ConvertFrom-Json -AsHashtable -ErrorAction Stop
Check 'job JSON includes event offsets, phase bars and snapshots' ($detail.timeline[0].offsetMs -eq 0 -and $detail.timeline[-1].offsetMs -eq 120000 -and
  $detail.phaseBars[0].durationMs -eq 80000 -and $detail.system[0].gpu.tempC -eq 83)

$env:CREW_TELEMETRY = '1'
try {
  $out = pwsh -NoProfile -File $jobsScript -Verdict fixture-model -Result rejected -Reason $privateReason 2>&1 | Out-String
  Check 'verdict accepts a known job and result' ($LASTEXITCODE -eq 0) $out
  $out = pwsh -NoProfile -File $jobsScript -Verdict fixture-model -Result accepted-with-fixes -Reason $privateReason -TestsPassed 2>&1 | Out-String
  $record = Read-CrewJobs | Where-Object id -eq 'fixture-model'
  $reviews = @(Read-TestTelemetry 'events' | Where-Object { $_.jobId -eq 'fixture-model' -and $_.type -eq 'job.reviewed' })
  Check 're-verdict overwrites job.json and appends a redacted event' ($LASTEXITCODE -eq 0 -and $record.verdict.result -eq 'accepted-with-fixes' -and
    $record.verdict.reason -eq $privateReason -and $record.verdict.testsPassed -and $record.verdict.ts -gt 0 -and $reviews.Count -eq 2 -and
    $reviews[-1].result -eq 'accepted-with-fixes' -and $reviews[-1].testsPassed -and $reviews[-1].reasonCode -and -not $reviews[-1].reason) $out
  $out = pwsh -NoProfile -File $jobsScript -Verdict fixture-model -Result invalid 2>&1 | Out-String
  Check 'verdict rejects an invalid result with exit 4' ($LASTEXITCODE -eq 4) $out
  $out = pwsh -NoProfile -File $jobsScript -Verdict fixture-missing -Result rejected 2>&1 | Out-String
  Check 'verdict rejects an unknown job with exit 4' ($LASTEXITCODE -eq 4) $out
  foreach ($status in 'starting', 'running', 'queued') {
    $activeId = "fixture-verdict-$status"
    New-TestAnalyticsJob -Id $activeId -Model 'fixture-speed' -Tier 'review' -Total 1000 -Start ($fixtureTime.ToUnixTimeMilliseconds()) -Fields @{ status = $status }
    $out = pwsh -NoProfile -File $jobsScript -Verdict $activeId -Result accepted 2>&1 | Out-String
    Check "verdict refuses $status jobs" ($LASTEXITCODE -eq 4 -and $out -match 'wait until it finishes' -and
      -not (Read-CrewJobs | Where-Object id -eq $activeId).verdict) $out
  }
} finally { $env:CREW_TELEMETRY = '0' }

$cfg = Read-CrewConfig
$scoreFixtures = @(
  @{ model = 'fixture-reliable'; clean = 4; jobs = 5; expected = 'reliable' },
  @{ model = 'fixture-review'; clean = 3; jobs = 5; expected = 'use-with-review' },
  @{ model = $cfg.tiers.local.model; clean = 1; jobs = 5; expected = 'avoid' },
  @{ model = 'fixture-insufficient'; clean = 2; jobs = 2; expected = 'not-enough-data' },
  @{ model = 'fixture-guard'; clean = 5; jobs = 5; expected = 'use-with-review'; guard = $true }
)
foreach ($fixture in $scoreFixtures) {
  for ($sample = 0; $sample -lt $fixture.jobs; $sample++) {
    $result = if ($sample -lt $fixture.clean) { 'accepted' } elseif ($sample -eq $fixture.clean) { 'accepted-with-fixes' } else { 'rejected' }
    $fields = @{ verdict = @{ result = $result; reason = $privateReason }; tokens = 100 }
    if ($fixture.guard -and $sample -eq 0) { $fields.outOfScope = @($privateName); $fields.bomStripped = @($privateName) }
    if ($fixture.expected -eq 'avoid' -and $sample -eq ($fixture.jobs - 1)) {
      $prunedId = 'fixture-pruned-local'
      $prunedStart = $fixtureTime.ToUnixTimeMilliseconds()
      Add-TestAnalyticsEvent -Stream 'events' -Entry @{ type = 'job.started'; jobId = $prunedId; model = $fixture.model; provider = 'ollama'; tier = 'local' } -Timestamp $prunedStart
      Add-TestAnalyticsEvent -Stream 'events' -Entry @{ type = 'job.ended'; jobId = $prunedId; status = 'done'; totalMs = 2000; category = 'summary' } -Timestamp ($prunedStart + 2000)
      Add-TestAnalyticsEvent -Stream 'events' -Entry @{ type = 'job.reviewed'; jobId = $prunedId; result = $result } -Timestamp ($prunedStart + 3000)
      continue
    }
    New-TestAnalyticsJob -Id "fixture-score-$($fixture.model -replace '[^a-z0-9-]', '-')-$sample" -Model $fixture.model -Tier 'local' -Total 2000 -Start ($fixtureTime.ToUnixTimeMilliseconds()) -Fields $fields -Phases @{ worker_run = 1000 }
  }
}
New-TestAnalyticsJob -Id 'fixture-unreviewed' -Model 'fixture-reliable' -Tier 'local' -Total 2000 -Start ($fixtureTime.ToUnixTimeMilliseconds())
$scorecard = pwsh -NoProfile -File $analyze -Scorecard -Json | ConvertFrom-Json -AsHashtable -ErrorAction Stop
Check 'scorecard includes exactly 29 of 50 clean jobs at the 58 percent threshold' (
  (Get-CrewScorecardVerdict @{ clean = 29; verdicted = 50; cleanRate = 29 / 50 } 0 @{ scorecard = @{ reviewPct = 58 } }) -eq 'use-with-review')
$escalationRows = @(
  ConvertTo-CrewAnalyticsJob @{ name = 'same'; model = 'fixture'; category = 'summary'; tier = 'local'; fallbackFrom = 'bulk'; ended = 1000 } @()
  ConvertTo-CrewAnalyticsJob @{ name = 'same'; model = 'fixture'; category = 'summary'; tier = 'bulk'; ended = 2000 } @()
  ConvertTo-CrewAnalyticsJob @{ name = 'same'; model = 'fixture'; category = 'summary'; tier = 'bulk'; fallbackFrom = 'local'; ended = 3000 } @()
)
Check 'only an explicit change to a higher tier is an escalation' (
  (Get-CrewScorecard $escalationRows $escalationRows $cfg).entries[0].escalationRate -eq (1 / 3))
foreach ($fixture in $scoreFixtures) {
  $score = $scorecard.entries | Where-Object { $_.model -eq $fixture.model -and $_.category -eq 'summary' }
  Check "scorecard rates $($fixture.model) as $($fixture.expected)" ($score.verdict -eq $fixture.expected -and
    $score.verdicted -eq $fixture.jobs -and $score.cleanRate -eq ($fixture.clean / $fixture.jobs) -and
    $score.acceptanceRate -eq ([math]::Min($fixture.clean + 1, $fixture.jobs) / $fixture.jobs))
}
Check 'unverdicted jobs count for time but not acceptance; guard paths count as violations' (
  ($scorecard.entries | Where-Object model -eq 'fixture-reliable').jobs -eq 6 -and
  ($scorecard.entries | Where-Object model -eq 'fixture-guard').guardViolationsPerJob -eq 0.4 -and $scorecard.trend.Count -gt 0)
$weekly = pwsh -NoProfile -File $analyze -Weekly -Json | ConvertFrom-Json -AsHashtable -ErrorAction Stop
Check 'weekly JSON reports local work and usage' ($weekly.localJobs -gt 0 -and $weekly.estimatedCodexTimeSavedMs -gt 0 -and $weekly.usage.Contains('codex'))
$offloadRows = @(
  ConvertTo-CrewAnalyticsJob @{ tier = 'bulk'; provider = 'ollama'; status = 'failed'; started = 1000; durationSec = 2 } @()
  ConvertTo-CrewAnalyticsJob @{ tier = 'local'; provider = 'codex'; status = 'done'; started = 1000; durationSec = 3 } @()
  ConvertTo-CrewAnalyticsJob @{ tier = 'local'; provider = 'ollama'; status = 'queued' } @()
  ConvertTo-CrewAnalyticsJob @{ tier = 'local'; provider = 'ollama'; status = 'refused'; started = 1000 } @()
  ConvertTo-CrewAnalyticsJob @{ tier = 'local'; provider = 'ollama'; status = 'failed' } @()
)
$offload = Get-CrewWeeklyAnalysis $offloadRows $cfg
Check 'weekly offload counts actual started Ollama work separately from queued or refused requests' (
  $offload.localJobs -eq 1 -and $offload.localQueuedOrRefused -eq 2 -and $offload.estimatedCodexTimeSavedMs -eq 2000)

$exportPathLabel = '/private/fixture-model.gguf'
$exportUrlLabel = 'https://fixture.invalid/model?label=private'
$exportModels = @(@{ name = $exportPathLabel }, @{ name = $exportUrlLabel }, @{ name = $cfg.tiers.local.baseModel })
$exportTs = $fixtureTime.ToUnixTimeMilliseconds()
New-TestAnalyticsJob -Id 'fixture-export-path' -Model $exportPathLabel -Tier 'local' -Total 1000 -Start $exportTs -Fields @{} -Phases @{} -EventFields @{ ollamaPsBefore = $exportModels; ollamaPsAfter = $exportModels }
New-TestAnalyticsJob -Id 'fixture-export-url' -Model $exportUrlLabel -Tier 'local' -Total 1000 -Start $exportTs
Add-TestAnalyticsEvent -Stream 'system' -Entry @{ jobId = 'fixture-export-path'; ollama = @{ loaded = $exportModels } } -Timestamp $exportTs

foreach ($extension in 'json', 'zip') {
  $bundle = Join-Path $env:HOME "crew-export.$extension"
  $receipt = pwsh -NoProfile -File $analyze -Export $bundle -Json | ConvertFrom-Json -AsHashtable -ErrorAction Stop
  $exportText = if ($extension -eq 'zip') {
    $zip = [IO.Compression.ZipFile]::OpenRead($bundle)
    try {
      $reader = [IO.StreamReader]::new($zip.GetEntry('telemetry.json').Open())
      try { $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $zip.Dispose() }
  } else { Get-Content -LiteralPath $bundle -Raw }
  $exportData = ConvertFrom-Json -InputObject $exportText -AsHashtable -ErrorAction Stop
  Check "$extension export keeps job IDs but drops private text" ($receipt.jobs -gt 0 -and 'fixture-model' -in $exportData.jobs.id -and
    $exportText -notmatch "$privateName|$privateReason|codex_limit|api.openai.com")
  $exportEnd = $exportData.events | Where-Object { $_.jobId -eq 'fixture-export-path' -and $_.type -eq 'job.ended' }
  $exportSystem = $exportData.system | Where-Object jobId -eq 'fixture-export-path'
  $expectedLabels = "other,other,$($cfg.tiers.local.baseModel)"
  Check "$extension export keeps only configured model and Ollama sample names" (
    @($exportData.jobs | Where-Object { $_.id -in 'fixture-export-path', 'fixture-export-url' -and $_.model -ceq 'other' }).Count -eq 2 -and
    @($exportData.events | Where-Object { $_.jobId -in 'fixture-export-path', 'fixture-export-url' -and $_.model -ceq 'other' }).Count -eq 2 -and
    $cfg.tiers.local.model -cin $exportData.jobs.model -and $cfg.tiers.local.baseModel -and
    ($exportEnd.ollamaPsBefore.name -join ',') -ceq $expectedLabels -and ($exportEnd.ollamaPsAfter.name -join ',') -ceq $expectedLabels -and
    ($exportSystem.ollama.loaded.name -join ',') -ceq $expectedLabels -and
    -not $exportText.Contains($exportPathLabel) -and -not $exportText.Contains($exportUrlLabel))
}

$cfg.routing.useScorecard = $true
[IO.File]::WriteAllText($configFile, ($cfg | ConvertTo-Json -Depth 8))
$out = pwsh -NoProfile -File $task -Name 'scorecard routing fixture' -Repo $work -Mode read -Tier local -Category summary -BriefFile (Join-Path $env:HOME 'brief.md') 2>&1 | Out-String
$routed = Read-CrewJobs | Where-Object name -eq 'scorecard routing fixture'
Check 'scorecard avoidance uses the pruned job to route a local job to Codex bulk' ($LASTEXITCODE -eq 0 -and $routed.provider -eq 'codex' -and
  $routed.tier -eq 'bulk' -and $routed.routingReason -eq 'scorecard-avoid' -and
  -not (Test-Path -LiteralPath (Join-Path $script:RunsDir "$prunedId/job.json")) -and
  (Test-Path -LiteralPath (Join-Path $telemetryDir 'state-scorecard.json'))) $out

}

. Invoke-TestSection -SectionName 'cancel queued jobs' -SectionBody {
. (Join-Path $crew 'crew-dashboard.ps1')
$now = [DateTimeOffset]::UtcNow
$stamp = $now.ToUnixTimeMilliseconds()
foreach ($state in 'queued', 'running', 'done') {
  $id = "cancel-test-$state"
  $folder = Join-Path $RunsDir $id
  $null = New-Item -ItemType Directory -Path $folder
  $record = @{ id = $id; status = $state; queuedAt = $now.AddMinutes(-1).ToString('o') }
  Write-CrewFileAtomic -Path (Join-Path $folder 'job.json') -Text ($record | ConvertTo-Json)
}
$env:CREW_TELEMETRY = '1'
try {
  $out = pwsh -NoProfile -File $cli cancel cancel-test-que 2>&1 | Out-String
  $exitCode = $LASTEXITCODE
  $cancelled = Read-CrewJobs | Where-Object id -eq 'cancel-test-queued'
  $cancelEvent = Read-CrewAnalyticsStream 'events' | Where-Object { $_.jobId -eq $cancelled.id -and $_.type -eq 'job.cancelled' }
  Check 'cancel marks a queued job cancelled and records the event' ($exitCode -eq 0 -and $cancelled.status -eq 'cancelled' -and
    $cancelled.ended -and $cancelled.reason -ceq 'Cancelled by the user' -and $cancelEvent.status -eq 'cancelled') $out
  foreach ($state in 'running', 'done') {
    $out = pwsh -NoProfile -File $cli cancel "cancel-test-$state" 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $unchanged = Read-CrewJobs | Where-Object id -eq "cancel-test-$state"
    Check "cancel refuses a $state job" ($exitCode -eq 4 -and $out -match 'not queued' -and $unchanged.status -eq $state) $out
  }
  $out = pwsh -NoProfile -File $cli cancel cancel-test-missing 2>&1 | Out-String
  Check 'cancel rejects an unknown ID' ($LASTEXITCODE -eq 4 -and $out -match 'No job ID') $out
} finally { $env:CREW_TELEMETRY = '0' }

$starting = [pscustomobject]@{ id = 'cancel-test-starting'; status = 'starting'; started = $now.AddSeconds(-5).ToString('o'); runnerPid = [Environment]::ProcessId }
$project = @{ id = 'cancel-test-project' }
$projected = ConvertTo-CrewDashboardJob -Record $starting -ProjectId $project.id -Now $now
Check 'dashboard preserves the starting state of a live job' ($projected.status -eq 'starting' -and $projected.durationSec -eq 5)
$now = [DateTimeOffset]::UtcNow
$row = ConvertTo-CrewDashboardJob -Record $cancelled -ProjectId $project.id -Now $now
$alerts = @(Get-CrewAlert -Jobs @($row) -Projects @($project) -Usage @{} -Mode @{} -Config (Read-CrewConfig) -Samples @{} -Now $now)
$health = Get-CrewProjectHealth -Project $project -Jobs @($row) -Alerts $alerts -MonthAgo ($stamp - 30 * 86400000L)
Check 'a cancelled job does not raise an alert or hurt project health' ($alerts.Count -eq 0 -and $health.health -eq 'healthy')
$memberJobs = @(Get-CrewAnalyticsJob -Events @($cancelEvent) -Records @($cancelled))
$figures = @(Get-CrewMemberFigure -Jobs $memberJobs -Records @($cancelled) -Cutoff $stamp -Now $now.ToUnixTimeMilliseconds())
Check 'crew figures count cancellation separately from failures' ($figures.Count -eq 1 -and $figures[0].tasks -eq 1 -and $figures[0].cancelled -eq 1 -and $figures[0].failed -eq 0)
}

. Invoke-TestSection -SectionName 'uninstall' -SectionBody {
$un = pwsh -NoProfile -File (Join-Path $Pkg 'uninstall.ps1') -RemoveFiles 2>&1 | Out-String
Check 'uninstall removes rules and files' (((Get-Content (Join-Path $claudeDir 'CLAUDE.md') -Raw) -notmatch 'codex-crew:start') -and -not (Test-Path $crew)) $un
if ($IsWindows) { Check 'uninstall removes the installed crew command' (-not (Test-Path -LiteralPath $shim)) $un }

}

Write-Output "CHECKS: $checksRun of $expectedChecks"
if ($checksRun -ne $expectedChecks) {
  $fail++
  Write-Output 'FAIL  check count mismatch: investigate skipped or extra checks; update $expectedChecks in tests/tests.ps1 when you add or remove checks.'
}
Write-Output "RESULT: $pass passed, $fail failed"
exit ([int]($fail -gt 0))
