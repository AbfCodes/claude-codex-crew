# Shared helpers for the Codex crew scripts. Dot-source it: . (Join-Path $PSScriptRoot 'crew-lib.ps1')
# Holds job records, usage readings (Claude and Codex) and the routing mode.

$script:CrewDir = $PSScriptRoot
$script:RunsDir = Join-Path $PSScriptRoot 'runs'
$script:ClaudeUsageFile = Join-Path $PSScriptRoot 'claude-usage.json'
$script:CodexUsageFile = Join-Path $PSScriptRoot 'codex-usage.json'
$script:UsageRefreshFile = Join-Path $PSScriptRoot 'locks' 'usage-refresh.json'
$script:CodexLimitFile = Join-Path $PSScriptRoot 'codex-limited.json'
. (Join-Path $PSScriptRoot 'crew-telemetry.ps1')

function Get-CrewSecretPattern {
  [ordered]@{
    'aws-access-key' = 'AKIA[0-9A-Z]{16}'
    'aws-secret-key' = '(?i)\b(?:aws_secret_access_key|aws_secret_key)[''"]?\s*[:=]\s*[''"]?(?<value>[A-Za-z0-9/+=]{40})'
    'github-token' = '(?:gh[pos]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})'
    'slack-token' = 'xox[a-z]-[A-Za-z0-9-]{10,}'
    'anthropic-key' = 'sk-ant-[A-Za-z0-9_-]{20,}'
    'openai-key' = 'sk-(?:proj-)?[A-Za-z0-9_-]{20,}'
    'private-key' = '-----BEGIN [A-Z0-9 -]*PRIVATE KEY-----'
    # Only quoted literals: `token = get_token()` in ordinary code must not block a patch.
    'generic-secret' = '(?i)(?:password|passwd|secret|api_key|apikey|token)[''"]?\s*[:=]\s*(?<quote>[''"])(?<value>[^\s''"]{8,})\k<quote>'
  }
}

function Get-CrewSecretMatch([string]$Text, [switch]$CheckEntropy) {
  $patterns = Get-CrewSecretPattern
  # In .env-like files values are usually unquoted.
  if ($CheckEntropy) { $patterns['generic-env-secret'] = '(?i)^\s*(?:export\s+)?\w*(?:password|passwd|secret|api_key|apikey|token)\w*\s*=\s*(?<value>[^\s#''"]{8,})' }
  $matched = [Collections.Generic.List[object]]::new()
  foreach ($rule in $patterns.Keys) {
    foreach ($match in [regex]::Matches($Text, $patterns[$rule])) {
      $value = if ($match.Groups['value'].Success) { $match.Groups['value'] } else { $match }
      $end = $value.Index + $value.Length
      if ($matched.Where({ $_.Index -lt $end -and $value.Index -lt ($_.Index + $_.Length) }, 'First').Count) { continue }
      $matched.Add($value)
      @{ rule = $rule; preview = $value.Value.Substring(0, 4) + '****' }
    }
  }
  if ($CheckEntropy -and $matched.Count -eq 0 -and $Text -cmatch '^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*\s*=\s*(?:"(?<value>[^"\r\n]+)"|''(?<value>[^''\r\n]+)''|(?<value>[^\s#''"]+))') {
    $value = $Matches.value
    if ($value.Length -ge 20) {
      $counts = [Collections.Generic.Dictionary[char, int]]::new()
      foreach ($character in $value.ToCharArray()) { $counts[$character]++ }
      $entropy = 0.0
      foreach ($count in $counts.Values) {
        $probability = $count / $value.Length
        $entropy -= $probability * [Math]::Log($probability, 2)
      }
      if ($entropy -gt 4.0) { @{ rule = 'high-entropy'; preview = $value.Substring(0, 4) + '****' } }
    }
  }
}

function Read-CrewConfig {
  $cfg = Get-Content -LiteralPath (Join-Path $script:CrewDir 'crew.json') -Raw | ConvertFrom-Json
  if ($null -eq $cfg.maxLocalConcurrent) { $cfg | Add-Member -NotePropertyName maxLocalConcurrent -NotePropertyValue 1 -Force }
  if ($null -eq $cfg.dispatcherPollSeconds) { $cfg | Add-Member -NotePropertyName dispatcherPollSeconds -NotePropertyValue 30 -Force }
  if ($null -eq $cfg.dispatcherLimitedPollSeconds) { $cfg | Add-Member -NotePropertyName dispatcherLimitedPollSeconds -NotePropertyValue 60 -Force }
  return $cfg
}

function Get-CrewGitTop([string]$Dir) {
  $top = & git -C $Dir rev-parse --show-toplevel 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $top) { return $null }
  return [IO.Path]::GetFullPath($top.Trim())
}

function ConvertTo-CrewRemote([string]$Remote) {
  $portSuffix = ''
  if ($Remote -match '^[a-z][a-z0-9+.-]*://') {
    $uri = $null
    if (-not [uri]::TryCreate($Remote, 'Absolute', [ref]$uri) -or -not $uri.Host) { return }
    $hostName = $uri.Host; $repoName = $uri.AbsolutePath.Trim('/')
    $defaultPort = @{ ssh = 22; git = 9418 }[$uri.Scheme]
    if (-not $uri.IsDefaultPort -and $uri.Port -ne $defaultPort) { $portSuffix = ':' + $uri.Port }
  } elseif ($Remote -match '^(?:[^@/:]+@)?(?<server>[^@/:]+):(?<repo>[^?#]+)$' -and $Remote -notmatch '^[a-z]:[/\\]') {
    $hostName = $Matches.server; $repoName = $Matches.repo.Trim('/')
  } else { return }
  $repoName = $repoName -replace '\.git$', ''
  if ($hostName -match '^[a-z0-9.-]+$' -and $repoName -match '^(?:[\w.-]+/)+[\w.-]+$') { "$($hostName.ToLowerInvariant())$portSuffix/$repoName" }
}

function Test-CrewLocalProjectPath([string]$Path, [switch]$SyntaxOnly) {
  if (-not $Path -or -not [IO.Path]::IsPathFullyQualified($Path) -or $Path -match '[\x00-\x1f]|(?:^|[\\/])\.{1,2}(?:[\\/]|$)') { return $false }
  if (-not $IsWindows) { return -not $Path.Contains('//') }
  if ($Path -notmatch '^[a-z]:[\\/]' -or $Path.Substring(2) -match '[:<>"|?*]|(?:[\\/])(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:LPT|COM)[0-9\u00b9\u00b2\u00b3]) *(?:[.\\/]|$)|[. ](?:[\\/]|$)') { return $false }
  return $SyntaxOnly -or [IO.DriveInfo]::new($Path.Substring(0, 1)).DriveType -eq [IO.DriveType]::Fixed
}

function Test-CrewRegisteredProject($Job, $Registry, [switch]$IncludeNonGit) {
  $location = $Job.gitTop
  if ($IncludeNonGit -and -not $location) { $location = $Job.repo }
  if ($Registry.version -ne 1 -or -not $Job.id -or $location -isnot [string] -or
      -not (Test-CrewLocalProjectPath $location -SyntaxOnly) -or $Registry.projects -isnot [Collections.IDictionary] -or
      $Registry.jobs -isnot [Collections.IDictionary] -or -not $Registry.jobs.Contains($Job.id)) { return $false }
  $entry = $Registry.projects[$Registry.jobs[$Job.id]]
  if (-not $entry -or -not $entry.key -or (($Job.gitTop -or $Job.projectKey) -and -not [string]::Equals($entry.key, $Job.projectKey, [StringComparison]::Ordinal))) { return $false }
  foreach ($path in $entry.paths) {
    if ([string]::Equals($path, $location, [StringComparison]::Ordinal)) { return Test-CrewLocalProjectPath $path }
  }
  return $false
}

function Get-CrewLocalProjectState([string]$Path) {
  $parents = [Collections.Generic.Stack[string]]::new()
  for ($dir = [IO.DirectoryInfo]::new($Path); $dir; $dir = $dir.Parent) { $parents.Push($dir.FullName) }
  foreach ($parent in $parents) {
    try { $flags = [IO.File]::GetAttributes($parent) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return 'repo-missing' }
    if (($flags -band [IO.FileAttributes]::ReparsePoint) -or -not ($flags -band [IO.FileAttributes]::Directory)) { return 'repo-changed' }
  }
}

function Get-CrewProjectPathKey([string]$Path) {
  if (-not $Path) { return '' }
  $normal = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Path))
  if ($IsWindows) { return $normal.ToLowerInvariant() }
  return $normal
}

function Get-CrewProjectOrigin([string]$Path, [switch]$IncludeOwner) {
  $hasGit = Test-Path -LiteralPath (Join-Path $Path '.git')
  if (-not $hasGit -and -not $IncludeOwner) { return @{ available = $true } }
  $pattern = if ($IncludeOwner) { '^(remote[.]origin[.]url|user[.]name)$' } else { '^remote[.]origin[.]url$' }
  $probe = Invoke-CrewProbe -Name git -Arguments @('-C', $Path, 'config', '--get-regexp', $pattern) -TimeoutSeconds 3
  $data = @{ available = $probe.Ok -or ($probe.Detail -eq 'exit 1' -and -not $probe.Output.Trim()) }
  if ($probe.Ok) {
    foreach ($line in $probe.Output -split '\r?\n') {
      if ($hasGit -and $line -cmatch '^remote[.]origin[.]url (.*)$') { $data.remote = ConvertTo-CrewRemote $Matches[1] }
      elseif ($IncludeOwner -and $line -cmatch '^user[.]name (.*)$') { $data.owner = $Matches[1] }
    }
  }
  return $data
}

function Get-CrewProjectKey([string]$Path, [string]$Remote) {
  if (-not $PSBoundParameters.ContainsKey('Remote') -and $Path) { $Remote = (Get-CrewProjectOrigin $Path).remote }
  if ($Remote) { return 'remote:' + $Remote.ToLowerInvariant() }
  if ($Path) { return 'path:' + (Get-CrewProjectPathKey $Path) }
  return 'unassigned'
}

function Read-CrewProjectProfile([string]$GitTop) {
  if (-not $GitTop) { return }
  $file = Join-Path $GitTop '.crew.json'
  if (-not (Test-Path -LiteralPath $file)) { return }
  try {
    $json = Get-Content -LiteralPath $file -Raw
    if (-not ($json | Test-Json)) { throw 'Expected valid JSON.' }
    $projectProfile = $json | ConvertFrom-Json -DateKind String -NoEnumerate
    if ($projectProfile -isnot [pscustomobject]) { throw 'Expected a JSON object.' }
    return $projectProfile
  } catch { throw "Invalid .crew.json at $file. Expected a valid JSON object." }
}

function Get-CrewTierProvider($Cfg, [string]$Tier) {
  if ($Tier -in 'local', 'local-plus' -and $Cfg.tiers.$Tier.provider -eq 'ollama') { return 'ollama' }
  return 'codex'
}

function Get-CrewOllamaUrl($Cfg) {
  $url = if ($env:OLLAMA_HOST) { $env:OLLAMA_HOST } elseif ($Cfg.ollamaUrl) { $Cfg.ollamaUrl } else { 'http://127.0.0.1:11434' }
  if ($url -notmatch '^https?://') { $url = "http://$url" }
  return $url.TrimEnd('/')
}

function Test-OllamaReady($Cfg, [switch]$LoopbackOnly) {
  try {
    $url = "$(Get-CrewOllamaUrl $Cfg)/api/tags"
    $options = @{}
    if ($LoopbackOnly) {
      $uri = [Uri]$url
      if ($uri.Scheme -notin 'http', 'https' -or $uri.UserInfo -or $uri.Host -notin '127.0.0.1', '[::1]', 'localhost') { return $null }
      if ($uri.Host -eq 'localhost') {
        $builder = [UriBuilder]::new($uri)
        $builder.Host = '127.0.0.1'
        $url = $builder.Uri.AbsoluteUri
      }
      $options = @{ NoProxy = $true; MaximumRedirection = 0 }
    }
    $tags = Invoke-RestMethod -Uri $url -ConnectionTimeoutSeconds 3 -OperationTimeoutSeconds 3 -ErrorAction Stop @options
    if ($null -ne $tags.models) { return ,@($tags.models | ForEach-Object { $_.name }) }
  } catch { }
  return $null
}

function Invoke-CrewOllama($Cfg, [string[]]$Arguments, [int]$TimeoutSeconds = 0) {
  $ollama = Get-Command ollama -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $ollama) { throw 'Ollama CLI not found on PATH.' }
  $previous = $env:OLLAMA_HOST
  try {
    $env:OLLAMA_HOST = Get-CrewOllamaUrl $Cfg
    if ($TimeoutSeconds) {
      $result = Invoke-CrewProbe -Name $ollama.Source -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
      if (-not $result.Ok) { throw "ollama $($Arguments[0]) $($Arguments[1]) failed or timed out." }
    } else {
      $output = & $ollama.Source @Arguments 2>&1
      if ($LASTEXITCODE -ne 0) { throw "ollama $($Arguments[0]) $($Arguments[1]) failed: $output" }
    }
  } finally { $env:OLLAMA_HOST = $previous }
}

function Test-CrewLocalNode([string]$Mode) {
  return $Mode -notin 'write', 'write-inplace' -or $null -ne (Get-Command node -CommandType Application -ErrorAction SilentlyContinue)
}

function Test-CrewLocalWorker($Tier, $Models, [string]$Mode) {
  return ($Tier.model -in $Models -or $Tier.baseModel -in $Models) -and (Test-CrewLocalNode $Mode)
}

function Initialize-CrewLocalModel($Cfg, $Tier, $Models, [int]$TimeoutSeconds = 0) {
  if ($Tier.model -in $Models) { return }
  if ($Tier.baseModel -notin $Models) { throw "Ollama model $($Tier.baseModel) is missing. Run: ollama pull $($Tier.baseModel)" }
  $modelfile = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::WriteAllText($modelfile, "FROM $($Tier.baseModel)`nPARAMETER num_ctx $($Tier.contextTokens)`n")
    Invoke-CrewOllama $Cfg @('create', $Tier.model, '-f', $modelfile) -TimeoutSeconds $TimeoutSeconds
  } finally { Remove-Item -LiteralPath $modelfile }
}

# Codex assumes a large context window for a model it does not know. This one-entry catalog gives
# the real one, so long jobs are compacted before Ollama cuts them off.
function Write-CrewLocalCatalog([string]$Path, $Tier) {
  $context = [int]$Tier.contextTokens
  $entry = [ordered]@{
    slug = $Tier.model; display_name = $Tier.model; description = 'Local model'
    context_window = $context; max_context_window = $context; effective_context_window_percent = 95
    apply_patch_tool_type = $null; shell_type = 'shell_command'
    base_instructions = 'You are a coding agent. Use the shell to read files and run checks.'
    default_reasoning_level = $Tier.effort; default_reasoning_summary = 'auto'
    supported_reasoning_levels = @(@{ effort = $Tier.effort; description = 'Thinking level set for this tier' })
    input_modalities = @('text'); truncation_policy = @{ mode = 'tokens'; limit = 6000 }
    supported_in_api = $true; visibility = 'list'; priority = 1
    support_verbosity = $false; supports_parallel_tool_calls = $false; supports_reasoning_summaries = $false
    supports_reasoning_summary_parameter = $false; supports_image_detail_original = $false; supports_search_tool = $false
    experimental_supported_tools = @(); additional_speed_tiers = @(); service_tiers = @()
  }
  [IO.File]::WriteAllText($Path, (@{ models = @($entry) } | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
}

function Start-GitRead([string]$Dir, [string[]]$Arguments) {
  $startInfo = [Diagnostics.ProcessStartInfo]::new('git')
  $startInfo.WorkingDirectory = $Dir
  $startInfo.RedirectStandardOutput = $true
  $startInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
  $startInfo.UseShellExecute = $false
  $startInfo.CreateNoWindow = $true
  foreach ($argument in $Arguments) { $startInfo.ArgumentList.Add($argument) }
  return [Diagnostics.Process]::Start($startInfo)
}

function Get-GitPathList([string]$Dir, [string[]]$Arguments) {
  $process = Start-GitRead -Dir $Dir -Arguments $Arguments
  try {
    $output = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw "Could not list paths in $Dir." }
    $output.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
  } finally { $process.Dispose() }
}

function Test-CrewLargeEditFile([string]$GitTop, [string[]]$AllowedPatterns, [double]$MaxKB) {
  if (-not $GitTop -or -not $AllowedPatterns.Count) { return $false }
  $tracked = $null
  foreach ($pattern in $AllowedPatterns) {
    $paths = @($pattern)
    if ([Management.Automation.WildcardPattern]::ContainsWildcardCharacters($pattern)) {
      if ($null -eq $tracked) { $tracked = @(Get-GitPathList -Dir $GitTop -Arguments @('ls-files', '-z')) }
      $paths += @($tracked | Where-Object { $_ -like $pattern })
    }
    foreach ($path in $paths) {
      if ([IO.Path]::IsPathRooted($path) -or ($path -split '/') -contains '..') { continue }
      $item = Get-Item -LiteralPath (Join-Path $GitTop $path) -Force -ErrorAction SilentlyContinue
      if ($item -is [IO.FileInfo] -and $item.Length -gt ($MaxKB * 1KB)) { return $true }
    }
  }
  return $false
}

function Get-CrewWorkerTier($Cfg, [string]$Tier, [string]$Mode, [bool]$NoLocal, [bool]$CodexSaver, [bool]$CodexOut, [string]$GitTop, [string[]]$AllowedPatterns) {
  if ($Mode -eq 'review' -and $Tier -in 'local', 'local-plus') { $Tier = 'review' }
  if ($NoLocal) {
    if ($Tier -eq 'local') { $Tier = 'bulk' }
    elseif ($Tier -eq 'local-plus') { $Tier = 'standard' }
  }
  $target = if ($Tier -eq 'bulk') { 'local' } elseif ($Tier -eq 'standard') { 'local-plus' }
  $reason = if ($Cfg.routing.localFirst -ne $false) { 'local-first' }
            elseif ($Cfg.routing.localFallback -and ($CodexSaver -or $CodexOut)) { 'codex pressure fallback' }
  $preferLocal = -not $NoLocal -and $Mode -ne 'review' -and $reason -and $target -and (Get-CrewTierProvider $Cfg $target) -eq 'ollama'
  $localTier = if ($preferLocal) { $target } elseif ((Get-CrewTierProvider $Cfg $Tier) -eq 'ollama') { $Tier }
  if ($localTier -and $Mode -in 'write', 'write-inplace') {
    $maxKB = if ($null -eq $Cfg.local.maxEditFileKB) { 20 } else { $Cfg.local.maxEditFileKB }
    if (Test-CrewLargeEditFile -GitTop $GitTop -AllowedPatterns $AllowedPatterns -MaxKB $maxKB) {
      $codexTier = if ($localTier -eq 'local') { 'bulk' } else { 'standard' }
      return @{ tier = $codexTier; reason = 'file too large for local' }
    }
  }
  if ($preferLocal) {
    return @{ tier = $Tier; localTier = $target; reason = $reason }
  }
  return @{ tier = $Tier }
}

# Replace a file in one step so readers (the board, the Control Room) never see it half
# written, and retry briefly while a reader holds it open on Windows.
function Write-CrewFileAtomic([string]$Path, [string]$Text) {
  if ([IO.Path]::GetFileName($Path) -ceq 'job.json' -and $MyInvocation.ScriptName -eq (Join-Path $PSScriptRoot 'codex-task.ps1') -and
      -not $RunQueued -and -not [IO.File]::Exists($Path)) {
    $admission = ConvertFrom-Json -InputObject $Text -AsHashtable -DateKind String
    if ($admission.id -cmatch '\A\d{4}-\d{6}-[a-f0-9]{4}\z' -and $Path -ceq (Join-Path $script:RunsDir $admission.id 'job.json') -and
        $admission.status -in 'starting', 'queued', 'refused' -and (Test-CrewLocalProjectPath ($admission.gitTop ?? $admission.repo))) {
      . (Join-Path $PSScriptRoot 'crew-projects-lib.ps1')
      $null = Get-CrewProjectModel @($admission) -Register
    }
  }
  $pending = "$Path.$PID.tmp"
  [IO.File]::WriteAllText($pending, $Text, [Text.UTF8Encoding]::new($false))
  for ($try = 1; ; $try++) {
    try { [IO.File]::Move($pending, $Path, $true); return }
    catch [IO.IOException], [UnauthorizedAccessException] {
      if ($try -ge 40) { Remove-Item -LiteralPath $pending -ErrorAction SilentlyContinue; throw }
      Start-Sleep -Milliseconds 50
    }
  }
}

function Read-CrewJobs([ref]$Available) {
  $directories = @(Get-ChildItem -LiteralPath $script:RunsDir -Directory -ErrorAction SilentlyContinue -ErrorVariable readErrors)
  if ($Available) { $Available.Value = -not $readErrors }
  $directories | ForEach-Object {
    $f = Join-Path $_.FullName 'job.json'
    if (Test-Path -LiteralPath $f) {
      try {
        $j = Get-Content -LiteralPath $f -Raw -ErrorAction Stop | ConvertFrom-Json -DateKind String -ErrorAction Stop
        $j | Add-Member -NotePropertyName dir -NotePropertyValue $_.FullName -Force
        $j
      } catch { if ($Available) { $Available.Value = $false } }
    }
  }
}

function Test-JobAlive($Job) {
  if ($Job.status -notin 'starting', 'running') { return $false }
  if (-not $Job.runnerPid) { return $false }
  return [bool](Get-Process -Id $Job.runnerPid -ErrorAction SilentlyContinue)
}

function ConvertFrom-Epoch($Seconds) {
  if (-not $Seconds) { return $null }
  return [DateTimeOffset]::FromUnixTimeSeconds([int64]$Seconds).LocalDateTime
}

# A window whose reset time has passed counts as empty, so routing returns to normal
# on its own after a reset, even before fresh numbers arrive.
function Get-EffectivePercent($Percent, $ResetsAt) {
  if ($null -eq $Percent) { return $null }
  if ($ResetsAt -and ([datetime]$ResetsAt) -lt (Get-Date)) { return 0 }
  return [double]$Percent
}

function Read-CrewUsageFile([string]$Path) {
  try { Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -DateKind String -ErrorAction Stop }
  catch { }
}

function Get-CrewUsageAge($AsOf) {
  if ($AsOf) { return [math]::Max(0, ((Get-Date) - ([datetime]$AsOf).ToLocalTime()).TotalMinutes) }
}

function Format-CrewUsageAge($AsOf) {
  $age = Get-CrewUsageAge $AsOf
  if ($null -eq $age) { return 'no reading yet' }
  return "$(if ($age -gt 15) { 'old reading, ' })$([math]::Floor($age)) min ago"
}

function Test-CrewUsageRefreshing {
  $path = Join-Path $script:CrewDir 'locks' 'usage-refresh.lock'
  try { [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite').Dispose() }
  catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { }
  catch [IO.IOException] { return $true }
  return $false
}

function Test-CrewUsageDue([int]$Minutes = 0) {
  $refresh = Read-CrewUsageFile $script:UsageRefreshFile
  $now = [datetime]::UtcNow
  foreach ($plan in 'codex', 'claude') {
    $attempt = $refresh.$plan
    if ($attempt.retryAt -and ([datetime]$attempt.retryAt).ToUniversalTime() -gt $now) { continue }
    if (-not $attempt.at -or ([datetime]$attempt.at).ToUniversalTime().AddMinutes($Minutes) -le $now) { return $true }
  }
  return $false
}

function Start-CrewUsageRefresh([int]$Minutes = 0) {
  if (-not (Test-CrewUsageRefreshing) -and (Test-CrewUsageDue $Minutes)) {
    try { Start-CrewDetachedScript (Join-Path $script:CrewDir 'crew-usage-refresh.ps1') -ScriptArgs @('-Minutes', "$Minutes") -InheritEnvironment }
    catch { }
  }
}

function ConvertTo-CrewUsage($Reading) {
  $fiveHourResets = if ($Reading.fiveHourResets) { ([datetime]$Reading.fiveHourResets).ToLocalTime() }
  $weeklyResets = if ($Reading.weeklyResets) { ([datetime]$Reading.weeklyResets).ToLocalTime() }
  [pscustomobject]@{
    fiveHour = Get-EffectivePercent $Reading.fiveHour $fiveHourResets; fiveHourResets = $fiveHourResets
    weekly = Get-EffectivePercent $Reading.weekly $weeklyResets; weeklyResets = $weeklyResets
    asOf = if ($Reading.asOf) { ([datetime]$Reading.asOf).ToLocalTime() }; source = $Reading.source
    reached = $Reading.reached; limitMarker = $null; limitedUntil = $null
  }
}

# Codex writes its exact plan limits into each saved session log after every turn.
function Get-CodexUsage {
  $result = ConvertTo-CrewUsage (Read-CrewUsageFile $script:CodexUsageFile)
  $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
  $sessions = Join-Path $codexHome 'sessions'
  # Logs live in sessions/yyyy/MM/dd; look back a week instead of walking every folder.
  $files = @()
  for ($i = 0; $i -lt 8 -and $files.Count -lt 5; $i++) {
    $day = (Get-Date).AddDays(-$i)
    $p = Join-Path $sessions $day.ToString('yyyy') $day.ToString('MM') $day.ToString('dd')
    if (Test-Path -LiteralPath $p) { $files += @(Get-ChildItem -LiteralPath $p -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue) }
  }
  $files = $files | Sort-Object LastWriteTime -Descending | Select-Object -First 5
  foreach ($f in $files) {
    # Once the limit is reached Codex logs rate_limits without numbers; keep the last real reading.
    $hit = Select-String -LiteralPath $f.FullName -Pattern '"rate_limits":\{.*"used_percent":' | Select-Object -Last 1
    if (-not $hit) { continue }
    try {
      $evt = $hit.Line | ConvertFrom-Json -DateKind String
      $rl = $evt.payload.rate_limits
      if (-not $evt.timestamp -or ($result.asOf -and ([datetime]$evt.timestamp).ToLocalTime() -le $result.asOf)) { continue }
      $result = ConvertTo-CrewUsage @{
        fiveHour = $rl.primary.used_percent; fiveHourResets = ConvertFrom-Epoch $rl.primary.resets_at
        weekly = $rl.secondary.used_percent; weeklyResets = ConvertFrom-Epoch $rl.secondary.resets_at
        reached = $rl.rate_limit_reached_type; asOf = $evt.timestamp; source = 'log'
      }
    } catch { }
  }
  # A reached limit belongs to the window that was full: once the 5-hour window has reset and the week has room, it no longer applies.
  $fiveHourPassed = $result.fiveHourResets -and $result.fiveHourResets -le (Get-Date)
  if ($result.reached -and (-not (@($result.fiveHourResets, $result.weeklyResets) | Where-Object { $_ -and $_ -gt (Get-Date) }) -or
      ($fiveHourPassed -and $result.weekly -lt [double](Read-CrewConfig).routing.codexStopAt))) { $result.reached = $null }
  $mark = Get-CodexLimitMarker
  $result.limitMarker = $mark
  if ($mark -and $mark.until -gt (Get-Date)) {
    $result.limitedUntil = $mark.until
  }
  return $result
}

function Get-CodexLimitMarker {
  if (Test-Path -LiteralPath $script:CodexLimitFile) {
    try {
      $mark = Get-Content -LiteralPath $script:CodexLimitFile -Raw | ConvertFrom-Json -DateKind String
      if ($mark.until) { return @{ until = [datetime]$mark.until; reason = $mark.reason; at = if ($mark.at) { ([datetime]$mark.at).ToLocalTime() } } }
    } catch { }
  }
}

# Called by the runner when Codex reports that a limit was hit.
function Set-CodexLimited([datetime]$Until, [string]$Reason) {
  $lock = Enter-CrewLock -Name 'registry' -TimeoutMs 30000
  try {
    $marker = [ordered]@{ until = $Until.ToString('s'); reason = $Reason; at = [datetime]::UtcNow.ToString('o') }
    Write-CrewFileAtomic -Path $script:CodexLimitFile -Text ($marker | ConvertTo-Json)
  } finally { Exit-CrewLock -Stream $lock }
}

function ConvertFrom-CodexRetryTime([string]$Text, [datetime]$Now = (Get-Date)) {
  $said = [regex]::Match($Text, '(?i)try again at (\d{1,2}:\d{2})\s*([AP]M)\b')
  if (-not $said.Success) { return }
  $time = [datetime]::MinValue
  if (-not [datetime]::TryParseExact("$($said.Groups[1].Value) $($said.Groups[2].Value)", 'h:mm tt',
      [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$time)) { return }
  $at = $Now.Date.Add($time.TimeOfDay)
  if ($at -le $Now) {
    if (($Now - $at).TotalHours -lt 2) { return $Now.AddMinutes(1) }
    return $at.AddDays(1)
  }
  return $at
}

function Get-ClaudeUsage {
  $result = ConvertTo-CrewUsage (Read-CrewUsageFile $script:ClaudeUsageFile)
  foreach ($source in 'status-line', 'manual') {
    $fallback = ConvertTo-CrewUsage (Read-CrewUsageFile (Join-Path $script:CrewDir 'locks' "usage-$source.json"))
    if ($fallback.asOf -and (-not $result.asOf -or $fallback.asOf -gt $result.asOf)) { $result = $fallback }
  }
  if ($result.source -eq 'status line') { $result.source = 'status-line' }
  if ($result.source -eq 'desktop app') { $result.source = 'manual' }
  return $result
}

function Save-ClaudeUsage($FiveHour, $FiveHourResets, $Weekly, $WeeklyResets, [string]$Source) {
  $toIso = { param($v) if ($v) { ([datetime]$v).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null } }
  $sourceName = if ($Source -eq 'status line') { 'status-line' } else { 'manual' }
  $usage = [ordered]@{
    fiveHour = $FiveHour; fiveHourResets = (& $toIso $FiveHourResets)
    weekly = $Weekly; weeklyResets = (& $toIso $WeeklyResets)
    asOf = [datetime]::UtcNow.ToString('o'); source = $sourceName
  }
  $dir = [IO.Directory]::CreateDirectory((Join-Path $script:CrewDir 'locks'))
  Write-CrewFileAtomic -Path (Join-Path $dir.FullName "usage-$sourceName.json") -Text ($usage | ConvertTo-Json)
}

function Test-CodexLimited($Codex, $Cfg) {
  if ($Codex.limitedUntil -or $Codex.reached) { return $true }
  $stop = [double]$Cfg.routing.codexStopAt
  return (($Codex.fiveHour -ge $stop) -or ($Codex.weekly -ge $stop))
}

# When Codex will be usable again: the weekly reset if the week is used up, else the 5-hour reset.
function Get-CodexResetTime($Codex, $Cfg) {
  if ($Codex.limitedUntil) { return $Codex.limitedUntil }
  if ($Codex.weekly -ge [double]$Cfg.routing.codexStopAt -and $Codex.weeklyResets -gt (Get-Date)) { return $Codex.weeklyResets }
  if ($Codex.fiveHourResets -gt (Get-Date)) { return $Codex.fiveHourResets }
  return $null
}

function Get-CrewWeeklyPace($Usage, $Cfg, [datetime]$Now = (Get-Date)) {
  if ($null -eq $Usage.weekly -or -not $Usage.weeklyResets) { return }
  $reset = ([datetime]$Usage.weeklyResets).ToUniversalTime()
  $nowUtc = $Now.ToUniversalTime()
  if ($reset -le $nowUtc) { return }
  $elapsed = [Math]::Max(0, ($nowUtc - $reset.AddDays(-7)).TotalDays / 7 * 100)
  $margin = if ($null -eq $Cfg.routing.weeklyPaceMargin) { 10 } else { [double]$Cfg.routing.weeklyPaceMargin }
  return @{ elapsedPct = $elapsed; overPace = $Usage.weekly -gt ($elapsed + $margin) }
}

function Test-CodexSaver($Codex, $Cfg, $Pace = (Get-CrewWeeklyPace $Codex $Cfg)) {
  return ($Codex.fiveHour -ge [double]$Cfg.routing.codexSaverAt -or $Codex.weekly -ge [double]$Cfg.routing.codexSaverAt -or $Pace.overPace)
}

function Get-CrewMode($Claude, $Codex, $Cfg) {
  $r = $Cfg.routing
  $claudeMax = (@($Claude.fiveHour, $Claude.weekly) | Where-Object { $null -ne $_ } | Measure-Object -Maximum).Maximum
  $codexMax = (@($Codex.fiveHour, $Codex.weekly) | Where-Object { $null -ne $_ } | Measure-Object -Maximum).Maximum
  $codexOut = Test-CodexLimited $Codex $Cfg
  $claudePace = Get-CrewWeeklyPace $Claude $Cfg
  $codexPace = Get-CrewWeeklyPace $Codex $Cfg
  $claudeSaver = $claudeMax -ge [double]$r.claudeSaverAt -or $claudePace.overPace
  $codexSaver = Test-CodexSaver -Codex $Codex -Cfg $Cfg -Pace $codexPace
  $claudeCritical = $claudeMax -ge [double]$r.claudeCriticalAt
  $mode = if ($codexOut -and $claudeCritical) { 'both-low' }
          elseif ($claudeCritical) { 'claude-critical' }
          elseif ($codexOut) { 'codex-out' }
          elseif ($codexSaver) { 'codex-saver' }
          elseif ($claudeSaver) { 'claude-saver' }
          else { 'normal' }
  $advice = switch ($mode) {
    'normal' { 'Use Codex for larger work. Claude plans, briefs, reviews and integrates.' }
    'claude-saver' { 'Claude reached its saver threshold or is over weekly pace. Only plan, write briefs, review and apply patches. Delegate other work to local models or Codex. Keep replies short; use Haiku or Sonnet helpers only.' }
    'claude-critical' { 'Claude is in its steering reserve (85% or more). Only review finished Codex jobs, apply or reject patches, write short briefs, and queue work with -Queue. No hands-on work or long explanations. Save a handoff note with crew-usage.ps1 -Handoff before the window runs out, and tell the user when Claude resets.' }
    'codex-out' { 'Codex is at its limit. Queue Codex-only work with -Queue.' }
    'codex-saver' { 'Codex reached its saver threshold or is over weekly pace. Prefer local models and review only risky changes. The hard tier is blocked during saver mode.' }
    'both-low' { 'Claude is in its steering reserve (85% or more) and Codex is at its limit. Only review finished Codex jobs, apply or reject patches, write short briefs, and queue work with -Queue. No hands-on work or long explanations. Save a handoff note with crew-usage.ps1 -Handoff before the window runs out, and tell the user both reset times.' }
  }
  if ($claudeSaver -and $mode -in 'codex-saver', 'codex-out') { $advice += ' Claude is also saving usage: keep replies short and focus on steering.' }
  [pscustomobject]@{ mode = $mode; advice = $advice; claudeMax = $claudeMax; codexMax = $codexMax; codexOut = $codexOut; claudePace = $claudePace; codexPace = $codexPace
                     codexResets = (Get-CodexResetTime $Codex $Cfg) }
}

function Enter-CrewLock([string]$Name, [int]$TimeoutMs) {
  $locks = Join-Path $script:CrewDir 'locks'
  $null = [IO.Directory]::CreateDirectory($locks)
  $path = Join-Path $locks "$Name.lock"
  $timer = [Diagnostics.Stopwatch]::StartNew()
  do {
    try {
      $gate = [IO.File]::Open("$path.gate", 'OpenOrCreate', 'ReadWrite', 'None')
      try {
        $stream = [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None')
        try {
          $owner = [Text.Encoding]::ASCII.GetBytes("$PID")
          $stream.SetLength(0)
          $stream.Write($owner, 0, $owner.Length)
          $stream.Flush()
          if ($Name -eq 'dispatcher') {
            $gate.SetLength(0)
            $gate.Write($owner, 0, $owner.Length)
            $gate.Flush()
          }
          return $stream
        } catch { $stream.Dispose(); throw }
      } finally { $gate.Dispose() }
    }
    catch [IO.IOException] {
      $remaining = $TimeoutMs - $timer.ElapsedMilliseconds
      if ($remaining -le 0) { break }
      Start-Sleep -Milliseconds ([Math]::Min(100, $remaining))
    }
  } while ($timer.ElapsedMilliseconds -lt $TimeoutMs)
  throw [TimeoutException]::new("Timed out waiting for the $Name lock: $path")
}

function Exit-CrewLock($Stream) {
  $path = $Stream.Name
  try { $gate = [IO.File]::Open("$path.gate", 'Open', 'ReadWrite', 'None') }
  catch [IO.IOException], [UnauthorizedAccessException] { $Stream.Dispose(); return }
  try {
    $Stream.Dispose()
    [IO.File]::Delete($path)
  } catch [IO.IOException], [UnauthorizedAccessException] { }
  finally { $gate.Dispose() }
}

function Get-CrewStaleLock([switch]$Remove) {
  foreach ($file in Get-ChildItem -LiteralPath (Join-Path $script:CrewDir 'locks') -File -Filter '*.lock' -ErrorAction SilentlyContinue) {
    $path = $file.FullName
    $gate = $null
    try { if ($Remove) { $gate = [IO.File]::Open("$path.gate", 'OpenOrCreate', 'ReadWrite', 'None') } }
    catch [IO.IOException] { continue }
    try {
      try {
        $reader = [IO.StreamReader]::new([IO.File]::Open($path, 'Open', 'ReadWrite', 'None'))
        try { $owner = $reader.ReadToEnd() } finally { $reader.Dispose() }
      } catch [IO.IOException] { continue }
      $ownerId = 0
      if ($owner -and (-not [int]::TryParse($owner, [ref]$ownerId) -or $ownerId -le 0 -or (Get-Process -Id $ownerId -ErrorAction SilentlyContinue))) { continue }
      if ($Remove) {
        try { [IO.File]::Delete($path) } catch [IO.IOException] { continue }
      }
      $file.Name
    } finally { if ($gate) { $gate.Dispose() } }
  }
}

function Remove-CrewStaleLock { Get-CrewStaleLock -Remove }

function Test-CrewDispatcherRunning([switch]$ReadOnly) {
  $path = [IO.Path]::Combine($script:CrewDir, 'locks', 'dispatcher.lock')
  $gate = $null
  try {
    if (-not [IO.File]::Exists($path) -and -not [IO.File]::Exists("$path.gate")) { return $false }
    if (-not $ReadOnly) { $gate = [IO.File]::Open("$path.gate", 'OpenOrCreate', 'ReadWrite', 'None') }
    [IO.File]::Open($path, 'Open', 'ReadWrite', 'None').Dispose()
  }
  catch [IO.FileNotFoundException] { return $false }
  catch [IO.DirectoryNotFoundException] { return $false }
  catch [IO.IOException] { return $true }
  finally { if ($gate) { $gate.Dispose() } }
  return $false
}

function Get-PwshPath {
  if ($IsWindows) { return Join-Path $PSHOME 'pwsh.exe' }
  return Join-Path $PSHOME 'pwsh'
}

# Store installs move on every update; the WindowsApps alias keeps saved commands working.
function Get-CrewStablePwshPath {
  $alias = if ($IsWindows -and $env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Microsoft' 'WindowsApps' 'pwsh.exe' }
  if ($alias -and (Test-Path -LiteralPath $alias)) { return $alias }
  return Get-PwshPath
}

function Invoke-CrewProbe([string]$Name, [string[]]$Arguments, [int]$TimeoutSeconds = 5) {
  $tool = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($IsWindows -and -not $tool) {
    $tool = Get-Command -Name $Name -CommandType ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
  }
  if (-not $tool) { return @{ Ok = $false; Detail = 'not on PATH'; Output = '' } }
  $start = [Diagnostics.ProcessStartInfo]::new($tool.Source)
  if ($IsWindows -and $tool.Source -match '\.(cmd|bat|ps1)$') {
    $start.FileName = Get-PwshPath
    $Arguments = @('-NoProfile', '-NonInteractive', '-CommandWithArgs',
      '$tool = $args[0]; $forward = @($args | Select-Object -Skip 1); & $tool @forward; exit $LASTEXITCODE', $tool.Source) + $Arguments
  }
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.RedirectStandardInput = $true
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
  $process = $null
  try {
    $process = [Diagnostics.Process]::Start($start)
    $process.StandardInput.Close()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSeconds * 1000) -or -not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout, $stderr), 1000)) {
      Stop-CrewProcessTree -Process $process
      return @{ Ok = $false; Detail = 'timed out'; Output = '' }
    }
    return @{ Ok = $process.ExitCode -eq 0; Detail = "exit $($process.ExitCode)"; Output = "$($stdout.Result)`n$($stderr.Result)" }
  } catch { return @{ Ok = $false; Detail = 'could not run'; Output = '' } }
  finally { if ($process) { $process.Dispose() } }
}

function Get-CrewRulesPattern {
  '<!-- codex-crew:start -->[\s\S]*?<!-- codex-crew:end -->'
}

function Set-CrewRulesBlock([string]$Path, [string]$Block) {
  $current = if (Test-Path -LiteralPath $Path) { Get-Content -LiteralPath $Path -Raw } else { "# Personal instructions (all projects)`n" }
  $pattern = Get-CrewRulesPattern
  $updated = if ($current -match $pattern) { [regex]::Replace($current, $pattern, { param($match) $Block }) }
  else { "$($current.TrimEnd())`n`n$Block`n" }
  Set-Content -LiteralPath $Path -Value $updated -Encoding utf8NoBOM -NoNewline
}

function Register-CrewHeartbeat {
  . (Join-Path $script:CrewDir 'crew-heartbeat-schedule.ps1')
  $pwsh = Get-CrewStablePwshPath
  Set-CrewHeartbeatSchedule -Pwsh $pwsh -ScriptPath (Join-Path $script:CrewDir 'crew-heartbeat.ps1')
  Save-CrewDispatcherEnvironment
  Set-Content -LiteralPath (Join-Path $script:CrewDir 'heartbeat.installed') -Value 'codex-crew-heartbeat' -Encoding utf8NoBOM
}

function Get-CrewShimText([string]$CrewPath) {
  $entry = (Join-Path $CrewPath 'crew.ps1').Replace('%', '%%')
  "@pwsh -NoProfile -File `"$entry`" %*`r`n"
}

function Save-CrewDispatcherEnvironment {
  $snapshot = @{}
  foreach ($key in 'PATH', 'HOME', 'CODEX_HOME', 'CLAUDE_CONFIG_DIR') {
    $value = [Environment]::GetEnvironmentVariable($key)
    if ($null -ne $value) { $snapshot[$key] = $value }
  }
  $envFile = Join-Path $script:CrewDir 'dispatcher-env.json'
  if ($env:OLLAMA_HOST) { $snapshot.OLLAMA_HOST = Get-CrewOllamaUrl (Read-CrewConfig) }
  $pending = "$envFile.$PID.tmp"
  $snapshot | ConvertTo-Json | Set-Content -LiteralPath $pending -Encoding utf8
  [IO.File]::Move($pending, $envFile, $true)
}

# How to start a background pwsh script on Windows without a visible window. Windows
# Terminal, the default console on Windows 11, ignores -WindowStyle Hidden and leaves an
# empty window open; conhost --headless runs the console app with no window at all.
function Get-CrewHeadlessLaunch([string]$Pwsh, [string]$ScriptPath, [string[]]$ScriptArgs = @()) {
  $arguments = @('--headless', "`"$Pwsh`"", '-NoProfile', '-File', "`"$ScriptPath`"") + $ScriptArgs
  return @{ FilePath = 'conhost.exe'; ArgumentList = $arguments; CommandLine = 'conhost.exe ' + ($arguments -join ' ') }
}

# Start a windowless background script that outlives the session that started it.
function Start-CrewDetachedScript([string]$ScriptPath, [string[]]$ScriptArgs = @(), [switch]$InheritEnvironment) {
  $pwsh = Get-PwshPath
  if ($IsWindows) {
    $launch = Get-CrewHeadlessLaunch -Pwsh $pwsh -ScriptPath $ScriptPath -ScriptArgs $ScriptArgs
    if ($InheritEnvironment) {
      return (Start-Process -FilePath $launch.FilePath -ArgumentList $launch.ArgumentList -WorkingDirectory $script:CrewDir -WindowStyle Hidden -PassThru -ErrorAction Stop).Id
    }
    $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $launch.CommandLine; CurrentDirectory = $script:CrewDir } -ErrorAction Stop
    if ($result.ReturnValue -ne 0) { throw "Could not start the background process (WMI code $($result.ReturnValue))." }
    return [int]$result.ProcessId
  }
  if ($IsLinux -and (Get-Command setsid -CommandType Application -ErrorAction SilentlyContinue)) {
    $launcher = 'setsid "$@" </dev/null >/dev/null 2>&1 & printf "%s\n" "$!"'
  } else {
    $launcher = 'nohup "$@" </dev/null >/dev/null 2>&1 & printf "%s\n" "$!"'
  }
  return [int](& /bin/sh -c $launcher sh $pwsh -NoProfile -File $ScriptPath @ScriptArgs)
}

function Start-CrewDispatcher([switch]$KeepEnvironment) {
  if (Test-CrewDispatcherRunning) { return 'running' }
  if (-not $KeepEnvironment) { Save-CrewDispatcherEnvironment }
  $null = Start-CrewDetachedScript (Join-Path $script:CrewDir 'codex-dispatch.ps1')
  return 'started'
}

function Get-CrewControlRoomBuild([string]$Path = $script:CrewDir) {
  $files = @(Get-ChildItem -LiteralPath $Path -File -Filter '*.ps1') + @(Get-ChildItem -LiteralPath (Join-Path $Path 'app') -File)
  $manifest = @(foreach ($file in $files | Sort-Object FullName -CaseSensitive) {
    "$([IO.Path]::GetRelativePath($Path, $file.FullName)): $((Get-FileHash -LiteralPath $file.FullName).Hash)"
  }) -join "`n"
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($manifest))).Substring(0, 12).ToLowerInvariant()
}

function Get-CrewControlRoomProcess([int]$ProcessId, [int]$ExpectedPort, [string]$Dashboard) {
  if ($ProcessId -le 0) { return }
  $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
  if (-not $process -or $process.ProcessName -ne 'pwsh') { return }
  if ($IsWindows) {
    $command = (Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$ProcessId").CommandLine
  } elseif ($IsLinux -and [IO.File]::Exists("/proc/$ProcessId/cmdline")) {
    $command = [IO.File]::ReadAllText("/proc/$ProcessId/cmdline").Replace([string][char]0, ' ')
  } else {
    $psCommand = Get-Command -Name 'ps' -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $command = & $psCommand -ww -p $ProcessId -o command=
  }
  $quoted = [regex]::Escape($Dashboard)
  if ($command -match "\s-File\s+['\x22]?$quoted['\x22]?\s+-Port\s+$ExpectedPort\s*$") { $process }
}

function Get-CrewControlRoomReceipt([string]$Path) {
  if (Test-Path -LiteralPath $Path -PathType Leaf) {
    try { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -DateKind String -ErrorAction Stop } catch { }
  }
}

function Get-CrewOwnedControlRoom($Receipt, [string]$Dashboard) {
  if ($Receipt.pid -isnot [ValueType] -or $Receipt.port -isnot [ValueType] -or $Receipt.port -lt 1 -or $Receipt.port -gt 65535) { return }
  $process = Get-CrewControlRoomProcess -ProcessId $Receipt.pid -ExpectedPort $Receipt.port -Dashboard $Dashboard
  if ($process -and $process.StartTime.ToUniversalTime().ToString('o') -ceq $Receipt.startTime) { $process }
}

function Stop-CrewControlRoom($Process, [string]$ReceiptPath) {
  $Process.Kill()
  if (-not $Process.WaitForExit(2000)) { throw 'The Control Room did not stop.' }
  Remove-Item -LiteralPath $ReceiptPath
}

function Get-CrewControlRoomShortcut {
  if ($IsWindows -and $env:APPDATA) { Join-Path $env:APPDATA 'Microsoft' 'Windows' 'Start Menu' 'Programs' 'Crew Control Room.lnk' }
}

function Install-CrewControlRoomShortcut([string]$CrewPath) {
  $path = Get-CrewControlRoomShortcut
  if (-not $path) { return }
  $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $path))
  $shell = New-Object -ComObject WScript.Shell
  $link = $shell.CreateShortcut($path)
  $launch = Get-CrewHeadlessLaunch -Pwsh (Get-CrewStablePwshPath) -ScriptPath (Join-Path $CrewPath 'crew-app.ps1') -ScriptArgs '-Shortcut'
  $link.TargetPath = Join-Path $env:SystemRoot 'System32' $launch.FilePath
  $link.Arguments = $launch.ArgumentList -join ' '
  $link.WorkingDirectory = $CrewPath
  $link.Description = 'Open the Crew Control Room'
  $icon = Join-Path $CrewPath 'app' 'icon.ico'
  if (Test-Path -LiteralPath $icon -PathType Leaf) { $link.IconLocation = "$icon,0" }
  $link.Save()
}

function Uninstall-CrewControlRoomShortcut([string]$CrewPath) {
  $path = Get-CrewControlRoomShortcut
  if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
  $shell = New-Object -ComObject WScript.Shell
  $link = $shell.CreateShortcut($path)
  $scriptPath = [regex]::Escape('"' + (Join-Path $CrewPath 'crew-app.ps1') + '"')
  if ([IO.Path]::GetFileName($link.TargetPath) -eq 'conhost.exe' -and $link.Arguments -match "\s-File\s+$scriptPath\s+-Shortcut\s*$") { Remove-Item -LiteralPath $path }
}

function Write-CrewLog([string]$Path, [string]$Text) {
  $maxKB = (Read-CrewConfig).dispatcherLogMaxKB
  if ($null -eq $maxKB) { $maxKB = 256 }
  if ((Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).Length -gt ([double]$maxKB * 1KB)) {
    Move-Item -LiteralPath $Path -Destination "$Path.1" -Force
  }
  Add-Content -LiteralPath $Path -Value "$((Get-Date).ToString('s'))  $Text" -Encoding utf8
}

function Stop-CrewProcessTree($Process) {
  try { $Process.Kill($true) } catch { }
}

function Get-CodexLaunch([int]$LookupTimeoutSeconds = 0) {
  if ($IsWindows) {
    $node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($node) {
      $candidates = @()
      $cmd = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($cmd.Source) {
        $dir = Split-Path $cmd.Source
        $candidates += Join-Path $dir 'node_modules' '@openai' 'codex' 'bin' 'codex.js'
        $candidates += Join-Path $dir 'codex.js'
      }
      if ($env:APPDATA) { $candidates += Join-Path $env:APPDATA 'npm' 'node_modules' '@openai' 'codex' 'bin' 'codex.js' }
      foreach ($entry in $candidates) {
        if (Test-Path -LiteralPath $entry -PathType Leaf) { return @{ FilePath = $node.Source; PrefixArgs = @($entry) } }
      }
      if (Get-Command npm.cmd -ErrorAction SilentlyContinue) {
        $root = if ($LookupTimeoutSeconds) {
          $probe = Invoke-CrewProbe -Name npm.cmd -Arguments @('root', '-g') -TimeoutSeconds $LookupTimeoutSeconds
          if ($probe.Ok) { $probe.Output.Trim() }
        } else {
          $npmRoot = & npm.cmd root -g 2>$null
          if ($LASTEXITCODE -eq 0) { $npmRoot }
        }
        if ($root) {
          $entry = Join-Path $root '@openai' 'codex' 'bin' 'codex.js'
          if (Test-Path -LiteralPath $entry -PathType Leaf) { return @{ FilePath = $node.Source; PrefixArgs = @($entry) } }
        }
      }
    }
    $exe = Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  }
  else { $exe = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 }
  if ($exe) { return @{ FilePath = $exe.Source; PrefixArgs = @() } }
  throw 'Codex CLI not found. Install with Node.js and npm install -g @openai/codex, or brew install codex on macOS. Then run: codex login'
}

function Format-Pct($Value) { if ($null -eq $Value) { '?' } else { '{0:0}%' -f $Value } }
function Format-CrewWeek($Usage, $Pace) {
  $text = 'week ' + (Format-Pct $Usage.weekly)
  if ($Pace) { $text += ' (pace ' + (Format-Pct $Pace.elapsedPct) + ')' }
  if ($Pace.overPace) { $text += ' over pace' }
  return $text
}
function Format-At($When, [datetime]$Now = (Get-Date), [switch]$ClockOnly) {
  if (-not $When) { return '?' }
  $at = [datetime]$When
  if ($ClockOnly) {
    if ($at.Date -eq $Now.Date) { return $at.ToString('HH:mm') }
    return $at.ToString('ddd HH:mm')
  }
  $clock = if ($at.Date -eq $Now.Date) { $at.ToString('HH:mm') }
           elseif ($at.Date -eq $Now.Date.AddDays(1)) { 'tomorrow ' + $at.ToString('HH:mm') }
           else { $at.ToString('ddd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
  $left = $at - $Now
  $relative = if ($left.TotalSeconds -le 0) { 'passed' }
              elseif ($left.TotalDays -ge 2) { "in $([math]::Floor($left.TotalDays)) d" }
              elseif ($left.TotalHours -ge 1) { "in $([math]::Floor($left.TotalHours)) h" }
              else { "in $([math]::Ceiling($left.TotalMinutes)) min" }
  return "$clock ($relative)"
}
