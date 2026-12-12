$script:CrewProjectCache = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
$script:CrewProjectColors = @('blue', 'orange', 'aqua', 'yellow', 'magenta', 'green', 'violet', 'red')

function ConvertTo-CrewRemote([string]$Remote) {
  if ($Remote -match '^[a-z][a-z0-9+.-]*://') {
    $uri = $null
    if (-not [uri]::TryCreate($Remote, 'Absolute', [ref]$uri) -or -not $uri.Host) { return }
    $hostName = $uri.Host; $repoName = $uri.AbsolutePath.Trim('/')
  } elseif ($Remote -match '^(?:[^@/:]+@)?(?<server>[^@/:]+):(?<repo>[^?#]+)$' -and $Remote -notmatch '^[a-z]:[/\\]') {
    $hostName = $Matches.server; $repoName = $Matches.repo.Trim('/')
  } else { return }
  $repoName = $repoName -replace '\.git$', ''
  if ($hostName -match '^[a-z0-9.-]+$' -and $repoName -match '^(?:[\w.-]+/)+[\w.-]+$') { "$($hostName.ToLowerInvariant())/$repoName" }
}

function Protect-CrewControlRoomText($Text) {
  if ($Text -isnot [string] -or -not $Text) { return $Text }
  $textWithoutCredentials = $Text -replace '(?i)(\b[a-z][a-z0-9+.-]*://)[^/\s@]+@', '$1' -replace '(?im)\b(Authorization\s*:\s*(?:Bearer|Basic)\s+)\S+', '$1[hidden]'
  if (Get-CrewSecretMatch $textWithoutCredentials | Select-Object -First 1) { return '[Text hidden because it may contain a credential.]' }
  return $textWithoutCredentials
}

function Protect-CrewControlRoomValue($Value) {
  if ($Value -is [Collections.IDictionary]) {
    $safe = [ordered]@{}
    foreach ($key in $Value.Keys) {
      $safe[$key] = if ($key -match '^(?:password|passwd|secret|(?:api|private)[_-]?key|(?:access|refresh)[_-]?token|token|authorization|credential)$') { '[hidden]' }
      else { Protect-CrewControlRoomValue $Value[$key] }
    }
    return $safe
  }
  if ($Value -is [array]) { return ,@(foreach ($item in $Value) { Protect-CrewControlRoomValue $item }) }
  return Protect-CrewControlRoomText $Value
}

function Read-CrewProjectText([string]$Path) {
  $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
  if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
  try {
    $stream = [IO.File]::OpenRead($item.FullName)
    try {
      $bytes = [byte[]]::new(64KB)
      $count = $stream.ReadAtLeast($bytes, $bytes.Length, $false)
      [Text.Encoding]::UTF8.GetString($bytes, 0, $count).TrimStart([char]0xFEFF)
    } finally { $stream.Dispose() }
  } catch [IO.IOException] { }
}

# A project with a broken settings file must not take the whole app down.
function Read-CrewProjectJson([string]$Path) {
  $text = Read-CrewProjectText $Path
  if (-not $text) { return }
  try { $value = ConvertFrom-Json -InputObject $text -AsHashtable -ErrorAction Stop } catch { return }
  if ($value -is [Collections.IDictionary]) { return $value }
}

function Get-CrewProjectSource([string]$Path) {
  $now = [Environment]::TickCount64
  $pathKey = Get-CrewProjectPathKey $Path
  $cached = $script:CrewProjectCache[$pathKey]
  if ($cached -and $now - $cached.checked -lt 300000) { return $cached }
  $data = @{ checked = $now; defaults = @{}; stack = @(); remote = $null }
  $script:CrewProjectCache[$pathKey] = $data
  $folder = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
  if (-not $folder -or -not $folder.PSIsContainer -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $data }
  for ($parent = $folder.Parent; $parent; $parent = $parent.Parent) {
    if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $data }
  }
  $PSNativeCommandUseErrorActionPreference = $false
  if (Test-Path -LiteralPath (Join-Path $Path '.git')) {
    $data.remote = ConvertTo-CrewRemote (git -C $Path config --get remote.origin.url 2>$null | Select-Object -First 1)
  }
  $meta = (Read-CrewProjectJson (Join-Path $Path '.crew.json')).project
  $package = Read-CrewProjectJson (Join-Path $Path 'package.json')
  foreach ($field in 'name', 'description', 'owner', 'environment', 'priority', 'dependsOn') {
    if ($meta -is [Collections.IDictionary] -and $meta.Contains($field)) {
      if ($field -eq 'dependsOn') { $data.defaults[$field] = @($meta[$field] | Where-Object { $_ -is [string] -and $_ -cmatch '^[a-z0-9][a-z0-9-]{0,39}$' }) }
      elseif ($meta[$field] -is [string]) { $data.defaults[$field] = Protect-CrewControlRoomText $meta[$field] }
    }
  }
  if (-not $data.defaults.description) {
    if ($package.description -is [string]) { $data.defaults.description = Protect-CrewControlRoomText $package.description }
    if (-not $data.defaults.description) {
      foreach ($paragraph in (Read-CrewProjectText (Join-Path $Path 'README.md')) -split '\r?\n\s*\r?\n') {
        if ($paragraph -match '(?m)^\s*(?:===|---|\x60\x60\x60|[-*+] |\||\d+\. )' -or [regex]::Matches($paragraph, '\]\(').Count -gt 1) { continue }
        $plain = @($paragraph -split '\r?\n' | Where-Object { $_ -notmatch '^\s*(?:#|!\[|\[!\[|<|>)' }) -join ' '
        $plain = ($plain -replace '!\[[^\]]*\]\([^)]*\)|<[^>]*>', '' -replace '\[([^\]]+)\]\([^)]*\)', '$1' -replace '[*_~\x60]', '').Trim()
        if ($plain.Length -gt 160) { $plain = $plain -match '^.{30,200}?[.!?](?=\s)' ? $Matches[0] : $plain.Substring(0, 159).TrimEnd() + '…' }
        if ($plain) { $data.defaults.description = Protect-CrewControlRoomText $plain; break }
      }
    }
  }
  if (-not $data.defaults.owner) {
    $data.defaults.owner = if ($data.remote) { ($data.remote -split '/')[-2] } else { Protect-CrewControlRoomText (git -C $Path config --get user.name 2>$null | Select-Object -First 1) }
  }
  $files = @(Get-ChildItem -LiteralPath $Path -File -ErrorAction SilentlyContinue | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
  $data.stack = @(
    if ('package.json' -in $files.Name) { 'Node.js' }
    if ('tsconfig.json' -in $files.Name) { 'TypeScript' }
    if ($package.dependencies.next -or $package.devDependencies.next) { 'Next.js' }
    if ($package.dependencies.react -or $package.devDependencies.react) { 'React' }
    if ('pyproject.toml' -in $files.Name -or 'requirements.txt' -in $files.Name) { 'Python' }
    if ('Cargo.toml' -in $files.Name) { 'Rust' }
    if ('go.mod' -in $files.Name) { 'Go' }
    if ('.sln' -in $files.Extension -or '.csproj' -in $files.Extension) { '.NET' }
    if ('.ps1' -in $files.Extension -or (Get-ChildItem -LiteralPath $Path -Directory -ErrorAction SilentlyContinue | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.ps1' -ErrorAction SilentlyContinue } | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } | Select-Object -First 1)) { 'PowerShell' }
  )
  return $data
}

function Get-CrewProjectPath($Job) {
  $path = if ($Job.gitTop) { $Job.gitTop } else { $Job.repo }
  if ($path) {
    try { return [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($path)) } catch [ArgumentException] { }
  }
}

function Get-CrewProjectPathKey([string]$Path) {
  if ($IsWindows) { return $Path.ToLowerInvariant() }
  return $Path
}

function Get-CrewProjectModel($Records, [DateTimeOffset]$Now = [DateTimeOffset]::Now, [string]$UpdateId, $Overrides, [string]$AlertId, [bool]$Dismissed) {
  $lock = Enter-CrewLock -Name 'projects' -TimeoutMs 3000
  if (-not $lock) { throw 'Project registry is busy.' }
  try {
    $file = Join-Path $script:CrewDir 'projects.json'
    $registry = @{ version = 1; projects = @{}; dismissed = @{} }; $corrupt = $false
    if (Test-Path -LiteralPath $file -PathType Leaf) {
      $text = [IO.File]::ReadAllText($file)
      try {
        $loaded = ConvertFrom-Json -InputObject $text -AsHashtable -ErrorAction Stop
        if ($loaded.version -ne 1 -or $loaded.projects -isnot [Collections.IDictionary] -or $loaded.dismissed -isnot [Collections.IDictionary]) { throw 'Invalid registry' }
        foreach ($id in $loaded.projects.Keys) {
          $entry = $loaded.projects[$id]
          if ($id -cnotmatch '^[a-z0-9][a-z0-9-]{0,39}$' -or $entry.key -isnot [string] -or -not $entry.key -or
              $entry.overrides -isnot [Collections.IDictionary] -or $entry.defaults -isnot [Collections.IDictionary] -or $entry.paths -isnot [array] -or
              ($entry.paths | Where-Object { $_ -isnot [string] -or -not $_ } | Select-Object -First 1)) { throw 'Invalid project' }
        }
        $registry = $loaded
      } catch {
        $corrupt = $true
        Write-CrewFileAtomic "$file.bak-$($Now.ToUnixTimeMilliseconds())" $text
      }
    }
    $before = ConvertTo-Json $registry -Depth 15 -Compress
    $byPath = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $byKey = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $exists = [Collections.Generic.Dictionary[string,bool]]::new([StringComparer]::Ordinal)
    foreach ($id in $registry.projects.Keys) {
      $entry = $registry.projects[$id]; $byKey[$entry.key] = $id
      foreach ($path in $entry.paths) { $byPath[(Get-CrewProjectPathKey $path)] = $id }
    }
    $jobs = @{}; $updated = @{}; $known = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $sources = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $ordered = @($Records | Where-Object id | Sort-Object id | ForEach-Object {
      $path = Get-CrewProjectPath $_; $pathKey = Get-CrewProjectPathKey $path
      if ($path -and -not $exists.ContainsKey($pathKey)) { $exists[$pathKey] = Test-Path -LiteralPath $path -PathType Container }
      $found = $path -and $exists[$pathKey]
      $metadata = if ($found) { Get-CrewProjectSource $path } else { @{} }
      $id = $byPath[$pathKey]
      $key = if ($id) { $registry.projects[$id].key } elseif ($metadata.remote) { 'remote:' + $metadata.remote.ToLowerInvariant() } elseif ($path) { 'path:' + $pathKey } else { 'unassigned' }
      if ($found -and -not $sources.ContainsKey($key)) { $sources[$key] = $metadata }
      if ($found -and $_.session) {
        $matchKey = [IO.Path]::GetFileName($path) + [char]0 + $_.session
        if (-not $known.ContainsKey($matchKey)) { $known[$matchKey] = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
        [void]$known[$matchKey].Add($key)
      }
      @{ record = $_; path = $path; pathKey = $pathKey; found = $found; key = $key }
    })
    $assign = {
      param($Row, [string]$key)
      $metadata = $sources[$key]
      $Id = $byPath[$Row.pathKey]
      if (-not $Id) {
        $Id = ''
        if (-not $byKey.TryGetValue($key, [ref]$Id)) {
          $leaf = if ($metadata.remote) { ($metadata.remote -split '/')[-1] } elseif ($Row.path) { [IO.Path]::GetFileName($Row.path) } else { 'Unassigned' }
          if (-not $leaf) { $leaf = 'Project' }
          $base = ($leaf.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
          if (-not $base) { $base = 'project' }
          $base = $base.Substring(0, [Math]::Min(40, $base.Length)).TrimEnd('-'); $Id = $base
          for ($index = 2; $registry.projects.Contains($Id) -or ($Id -eq 'unassigned' -and $key -ne 'unassigned'); $index++) {
            $suffix = "-$index"; $Id = $base.Substring(0, [Math]::Min($base.Length, 40 - $suffix.Length)).TrimEnd('-') + $suffix
          }
          $colors = @($registry.projects.Values | ForEach-Object { $_.overrides.color ?? $_.defaults.color })
          $color = $script:CrewProjectColors | Where-Object { $_ -notin $colors } | Select-Object -First 1
          $registry.projects[$Id] = @{ key = $key; paths = @(); overrides = @{}; defaults = @{
            name = (Get-Culture).TextInfo.ToTitleCase(($leaf -replace '[-_.]+', ' ').ToLowerInvariant()); description = $null; owner = $null
            environment = 'development'; priority = 'normal'; color = $color ?? $script:CrewProjectColors[$registry.projects.Count % 8]
            remote = $metadata.remote; stack = @(); dependsOn = @()
          } }
          $byKey[$key] = $Id
        }
      }
      $entry = $registry.projects[$Id]
      if ($Row.path -and -not $byPath.ContainsKey($Row.pathKey)) { $entry.paths += $Row.path; $byPath[$Row.pathKey] = $Id }
      if ($metadata -and -not $updated.ContainsKey($Id)) {
        $updated[$Id] = $true
        $leaf = if ($metadata.remote) { ($metadata.remote -split '/')[-1] } elseif ($key.StartsWith('path:')) { [IO.Path]::GetFileName($key.Substring(5)) }
        $entry.defaults.name = if ($metadata.defaults.name) { $metadata.defaults.name }
          elseif ($leaf) { (Get-Culture).TextInfo.ToTitleCase(($leaf -replace '[-_.]+', ' ').ToLowerInvariant()) } else { $entry.defaults.name }
        $entry.defaults.description = $metadata.defaults.description
        $entry.defaults.owner = $metadata.defaults.owner
        $entry.defaults.environment = if ($metadata.defaults.environment -cin 'development', 'staging', 'production', 'none') { $metadata.defaults.environment } else { 'development' }
        $entry.defaults.priority = if ($metadata.defaults.priority -cin 'high', 'normal', 'low') { $metadata.defaults.priority } else { 'normal' }
        $entry.defaults.dependsOn = @($metadata.defaults.dependsOn | Where-Object { $_ -is [string] })
        $entry.defaults.stack = @($metadata.stack)
      }
      $jobs[$Row.record.id] = $Id
    }
    foreach ($row in $ordered) {
      $key = $row.key
      if ($row.path -and -not $row.found -and -not $byPath.ContainsKey($row.pathKey) -and $row.record.session) {
        $matching = $known[([IO.Path]::GetFileName($row.path) + [char]0 + $row.record.session)]
        if ($matching.Count -eq 1) { $key = $matching | Select-Object -First 1 }
      }
      & $assign $row $key
    }
    if ($UpdateId) {
      if (-not $registry.projects.Contains($UpdateId)) { throw [Collections.Generic.KeyNotFoundException]::new() }
      Test-CrewProjectOverride -Values $Overrides -Id $UpdateId -Projects $registry.projects
      foreach ($field in $Overrides.Keys) {
        if ($null -eq $Overrides[$field]) { $registry.projects[$UpdateId].overrides.Remove($field) }
        else { $registry.projects[$UpdateId].overrides[$field] = $Overrides[$field] }
      }
    }
    if ($AlertId) {
      if ($Dismissed -and -not $registry.dismissed.Contains($AlertId)) { $registry.dismissed[$AlertId] = $Now.ToUnixTimeMilliseconds() }
      elseif (-not $Dismissed) { $registry.dismissed.Remove($AlertId) }
    }
    foreach ($key in @($registry.dismissed.Keys)) {
      if ($registry.dismissed[$key] -lt $Now.AddDays(-30).ToUnixTimeMilliseconds()) { $registry.dismissed.Remove($key) }
    }
    $after = ConvertTo-Json $registry -Depth 15 -Compress
    if ($corrupt -or $before -cne $after) { Write-CrewFileAtomic $file $after }
    $projects = @(foreach ($id in $registry.projects.Keys | Sort-Object) {
      $entry = $registry.projects[$id]; $default = $entry.defaults; $override = $entry.overrides
      $project = @{ id = $id; defaults = @{}; overridden = @($override.Keys | Sort-Object); remote = $default.remote; stack = @($default.stack)
        locations = @(foreach ($path in $entry.paths) {
          $pathKey = Get-CrewProjectPathKey $path
          if (-not $exists.ContainsKey($pathKey)) { $exists[$pathKey] = Test-Path -LiteralPath $path -PathType Container }
          @{ path = $path; exists = $exists[$pathKey] }
        })
        pinned = $override.pinned ?? $false; archived = $override.archived; usedBy = @()
        dependsOn = @(($override.dependsOn ?? $default.dependsOn) | Where-Object { $_ -and $_ -ne $id -and $registry.projects.Contains($_) } | Select-Object -Unique)
      }
      foreach ($field in 'name', 'description', 'owner', 'environment', 'priority', 'color') {
        $project.defaults[$field] = $default[$field]; $project[$field] = $override[$field] ?? $default[$field]
      }
      $project
    })
    foreach ($project in $projects) { $project.usedBy = @($projects | Where-Object { $project.id -in $_.dependsOn } | ForEach-Object id) }
    return @{ projects = $projects; jobs = $jobs; dismissed = $registry.dismissed }
  } finally { Exit-CrewLock $lock }
}

function Test-CrewProjectOverride($Values, [string]$Id, $Projects) {
  if ($Values -isnot [Collections.IDictionary]) { throw [ArgumentException]::new('Expected a JSON object.') }
  $limits = @{ name = 60; description = 300; owner = 60 }
  $choices = @{ environment = @('development', 'staging', 'production', 'none'); priority = @('high', 'normal', 'low'); color = $script:CrewProjectColors }
  foreach ($field in @($Values.Keys)) {
    $value = $Values[$field]
    if ($field -cnotin 'name', 'description', 'owner', 'environment', 'priority', 'color', 'pinned', 'archived', 'dependsOn') { throw [ArgumentException]::new('Unknown project field.') }
    if ($null -eq $value) { continue }
    if ($limits.ContainsKey($field)) {
      if ($value -isnot [string] -or $value -match '\p{Cc}' -or $value.Trim().Length -gt $limits[$field]) { throw [ArgumentException]::new("Invalid $field.") }
      $trimmed = $value.Trim()
      if ((Protect-CrewControlRoomText $trimmed) -cne $trimmed) { throw [ArgumentException]::new('Project text may not contain credentials.') }
      $Values[$field] = $trimmed
    } elseif ($choices.ContainsKey($field)) {
      if ($value -isnot [string] -or $value -cnotin $choices[$field]) { throw [ArgumentException]::new("Invalid $field.") }
    } elseif ($field -in 'pinned', 'archived') {
      if ($value -isnot [bool]) { throw [ArgumentException]::new("Invalid $field.") }
    } else {
      if ($value -isnot [array]) { throw [ArgumentException]::new('Invalid dependencies.') }
      foreach ($dependency in $value) {
        if ($dependency -isnot [string] -or $dependency -eq $Id -or -not $Projects.Contains($dependency)) { throw [ArgumentException]::new('Invalid dependency.') }
      }
      $Values[$field] = @($value | Select-Object -Unique)
    }
  }
}

function Get-CrewProjectHealth($Project, $Jobs, $Alerts, [long]$MonthAgo) {
  $counts = @{ critical = 0; warning = 0; info = 0 }
  $open = @($Alerts | Where-Object { $_.projectId -eq $Project.id -and -not $_.dismissed })
  foreach ($alert in $open) { $counts[$alert.severity]++ }
  $describe = {
    param($Severity)
    $first = ($open | Where-Object severity -eq $Severity | Select-Object -First 1).title
    if ($counts[$Severity] -gt 1) { "$first, and $($counts[$Severity] - 1) more." } else { "$first." }
  }
  $recent = @($Jobs | Where-Object { $_.status -in 'done', 'failed', 'lost', 'timeout' -and $_.endTs -ge $MonthAgo } | Sort-Object endTs -Descending | Select-Object -First 5)
  $health, $reason = if ($counts.critical) { 'problem', (& $describe 'critical') }
  elseif ($recent.Count -and @($recent | Where-Object status -ne 'done').Count * 2 -ge $recent.Count) { 'problem', 'At least half of the latest tasks did not finish.' }
  elseif ($counts.warning) { 'attention', (& $describe 'warning') }
  elseif (-not ($Jobs | Where-Object { ($_.endTs ?? $_.startTs ?? $_.queuedTs) -ge $MonthAgo } | Select-Object -First 1)) { 'unknown', 'No tasks in the last 30 days.' }
  else { 'healthy', 'Nothing needs your attention.' }
  return @{ health = $health; healthReason = $reason; openAlerts = $counts }
}

function Get-CrewAlert($Jobs, $Projects, $Usage, $Mode, $Config, $Samples, [DateTimeOffset]$Now, $Dismissed = @{}) {
  $nowTs = $Now.ToUnixTimeMilliseconds(); $dayAgo = $Now.AddDays(-1).ToUnixTimeMilliseconds()
  $weekAgo = $Now.AddDays(-7).ToUnixTimeMilliseconds(); $refusalCutoff = $Now.AddDays(-2).ToUnixTimeMilliseconds()
  $alerts = [Collections.Generic.List[object]]::new(); $ownHealth = @{}
  $emit = {
    param($Kind, $ProjectId, $Severity, $Title, $Detail, $Occurrence, $Rows = @(), $SinceTs = $nowTs, $Technical = $null, $Label = 'View details', $Command = $null)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$Occurrence))).Substring(0, 12).ToLowerInvariant()
    $id = '{0}:{1}:{2}' -f $Kind, ($ProjectId ?? 'computer'), $hash
    $alerts.Add(@{ id = $id; projectId = $ProjectId; severity = $Severity; kind = $Kind; title = $Title; detail = $Detail; technical = $Technical
      action = @{ label = $Label; command = $Command }; jobIds = @($Rows | ForEach-Object id); count = [Math]::Max(1, @($Rows).Count)
      sinceTs = $SinceTs; dismissed = $Dismissed.Contains($id)
    })
  }
  $byProject = @{}; foreach ($group in $Jobs | Group-Object { $_.projectId }) { $byProject[$group.Name] = $group.Group }
  foreach ($project in $Projects) {
    $id = $project.id; $rows = @($byProject[$id] | Where-Object { $_ }); $refusals = @{}
    foreach ($task in $rows | Group-Object -Property { $_.name ?? $_.id }) {
      $runs = @($task.Group | Sort-Object -Property @{ Expression = { $_.endTs ?? $_.startTs ?? $_.queuedTs } }, id -Descending)
      $newest = $runs | Where-Object status -in 'done', 'failed', 'lost', 'timeout' | Select-Object -First 1
      if ($newest.status -in 'failed', 'lost', 'timeout' -and $newest.endTs -ge $weekAgo) {
        $severity = if ($newest.status -ne 'timeout' -and $newest.endTs -ge $dayAgo) { 'critical' } else { 'warning' }
        & $emit 'task-failed' $id $severity ('“{0}” {1}' -f $task.Name, $(switch ($newest.status) { 'timeout' { 'ran out of time' }; 'lost' { 'stopped unexpectedly' }; default { 'did not finish' } })) 'Open the task to see what happened and what to do next.' $newest.id @($newest) $newest.endTs $newest.reason 'View task'
      }
      foreach ($run in $runs) {
        if ($run.status -ne 'refused') { if ($run.startTs -or $run.status -in 'done', 'running', 'failed', 'lost', 'timeout') { break }; continue }
        if (($run.endTs ?? $run.queuedTs) -lt $refusalCutoff) { continue }
        $key = ([string]$run.reason -replace '\s+', ' ').Trim().ToLowerInvariant()
        if (-not $refusals.ContainsKey($key)) { $refusals[$key] = [Collections.Generic.List[object]]::new() }
        $refusals[$key].Add($run)
      }
    }
    foreach ($key in $refusals.Keys | Sort-Object) {
      $group = @($refusals[$key] | Sort-Object -Property @{ Expression = { $_.endTs ?? $_.queuedTs } }, id -Descending)
      $command = if ($group[0].reason -match '(?im)\bRun:\s*([^\r\n]+)') { $Matches[1].Trim() }
      $title = if ($group.Count -eq 1) { "1 task couldn't start" } else { "$($group.Count) tasks couldn't start" }
      & $emit 'tasks-refused' $id 'warning' $title $(if ($command) { 'Something the local worker needs is missing. Run the command, then start the work again.' } else { 'Open the task to see what stopped it.' }) "$key/$($group[0].id)" $group ($group[-1].endTs ?? $group[-1].queuedTs) $group[0].reason 'View next step' $command
    }
    $review = @($rows | Where-Object { $_.needsReview -and -not $_.verdict } | Sort-Object endTs, id)
    if ($review.Count) {
      $severity = if ($review[0].endTs -lt $dayAgo) { 'warning' } else { 'info' }
      & $emit 'review-waiting' $id $severity $(if ($review.Count -eq 1) { '1 task is ready to review' } else { "$($review.Count) tasks are ready to review" }) 'Look over the changes before you use them.' ($review.id -join ',') $review $review[0].endTs $null 'Review the changes'
    }
    foreach ($job in $rows) {
      if ($job.status -eq 'done' -and -not $job.verdict -and $job.endTs -ge $weekAgo -and
          ($job.outOfScope -or $job.encodingBroken -or $job.blockedSecrets -or $job.largeDeletes)) {
        $technical = @(foreach ($field in 'outOfScope', 'encodingBroken', 'blockedSecrets', 'largeDeletes') {
          if ($job.$field) { "$field=$(@($job.$field).Count)" }
        }) -join ', '
        & $emit 'guard' $id 'warning' ('“{0}” needs a closer look' -f ($job.name ?? $job.id)) 'It changed something it was not meant to. Check the changes before you use them.' $job.id @($job) $job.endTs $technical 'Review the changes'
      }
    }
    $queued = @($rows | Where-Object { $_.status -eq 'queued' -and $_.queuedTs -and $_.queuedTs -lt $Now.AddHours(-1).ToUnixTimeMilliseconds() } | Sort-Object queuedTs, id)
    if ($queued.Count) {
      $limited = $Mode.codexOut -or $Mode.mode -in 'codex-out', 'both-low'
      $severity = if ($limited) { 'info' } else { 'warning' }
      $detail = if ($limited -and $Mode.codexResets) { "Codex is at its limit and is available again at $(Format-At -When $Mode.codexResets)." } elseif ($limited) { 'Codex is at its limit; the reset time is unknown.' } else { 'These tasks have waited more than an hour.' }
      & $emit 'queue-stuck' $id $severity $(if ($queued.Count -eq 1) { '1 task is still waiting to start' } else { "$($queued.Count) tasks are still waiting to start" }) $detail ($queued.id -join ',') $queued $queued[0].queuedTs
    }
    $ownHealth[$id] = Get-CrewProjectHealth -Project $project -Jobs $rows -Alerts $alerts -MonthAgo $Now.AddDays(-30).ToUnixTimeMilliseconds()
  }
  foreach ($project in $Projects) {
    foreach ($dependency in $project.dependsOn) {
      if ($ownHealth[$dependency].health -ne 'problem') { continue }
      $upstream = $Projects | Where-Object id -eq $dependency | Select-Object -First 1
      $occurrence = @($alerts | Where-Object { $_.projectId -eq $dependency -and -not $_.dismissed } | Sort-Object id | ForEach-Object id) -join ','
      if (-not $occurrence) { $occurrence = @($byProject[$dependency] | Where-Object status -in 'failed', 'lost', 'timeout' | Sort-Object endTs -Descending | Select-Object -First 5 | ForEach-Object id) -join ',' }
      & $emit 'dependency' $project.id 'warning' "$($upstream.name) needs attention" 'A project this one depends on has a problem.' "$dependency/$occurrence"
    }
  }
  $codexCritical = $false
  foreach ($plan in 'claude', 'codex') {
    $reading = $Usage.$plan; $thresholdName = $plan + 'SaverAt'; $threshold = $Config.routing.$thresholdName
    foreach ($window in @(@{ name = '5-hour'; value = $reading.fiveHour; resets = $reading.fiveHourResets }, @{ name = 'weekly'; value = $reading.weekly; resets = $reading.weeklyResets })) {
      if ($null -eq $window.value) { continue }
      $severity = if ($plan -eq 'codex' -and $Config.routing.codexStopAt -and $window.value -ge $Config.routing.codexStopAt) { 'critical' }
      elseif (($threshold -and $window.value -ge $threshold) -or ($plan -eq 'claude' -and $Config.routing.claudeCriticalAt -and $window.value -ge $Config.routing.claudeCriticalAt)) { 'warning' }
      elseif ($window.name -eq 'weekly' -and $reading.pace.overPace) { 'info' }
      if ($severity) {
        if ($plan -eq 'codex' -and $severity -eq 'critical') { $codexCritical = $true }
        $label = (Get-Culture).TextInfo.ToTitleCase($plan); $percent = [math]::Round($window.value)
        $detail = if ($window.resets) { "It resets at $(Format-At -When $window.resets)." } else { 'The reset time is unknown.' }
        & $emit 'usage' $null $severity "$label has used $percent% of its $($window.name) allowance" $detail "$plan/$($window.name)/$($window.resets)/$severity"
      }
    }
  }
  if (-not $codexCritical -and ($Mode.codexOut -or $Mode.mode -in 'codex-out', 'both-low')) {
    $detail = if ($Mode.codexResets) { "New tasks wait until it resets at $(Format-At -When $Mode.codexResets)." } else { 'The reset time is unknown.' }
    & $emit 'usage' $null 'critical' 'Codex has reached its allowance' $detail "limit/$($Mode.codexResets)"
  }
  if ($false -eq $Samples.local.up) { & $emit 'worker' $null 'info' 'Local AI is off' 'Start Ollama to run tasks on this computer. Codex still works.' 'offline' }
  elseif ($Samples.local.up) {
    foreach ($base in @($Config.tiers.local, $Config.tiers.'local-plus' | Where-Object { $_.model -and $_.model -notin $Samples.models -and $_.baseModel -match '^[a-z0-9][a-z0-9_./:-]*$' } | ForEach-Object baseModel | Select-Object -Unique)) {
      & $emit 'worker' $null 'warning' "Local AI is missing a model ($base)" 'Tasks meant for Local AI cannot start until you download it.' $base @() $nowTs $base 'Download model' "ollama pull $base"
    }
  }
  $computer = $Samples.computer
  if ($null -ne $computer.diskFreeGB -and $computer.diskFreeGB -lt 10) {
    $severity = if ($computer.diskFreeGB -lt 3) { 'critical' } else { 'warning' }
    & $emit 'computer' $null $severity 'Disk space is running low' 'Free up space so tasks can finish.' "disk/$severity" @() $computer.ts
  }
  $hot = $Samples.system | Where-Object { $_.ts -ge $Now.AddMinutes(-30).ToUnixTimeMilliseconds() -and $_.gpuTempC -ge 83 } | Sort-Object ts | Select-Object -First 1
  if ($hot) { & $emit 'computer' $null 'warning' 'The graphics card is hot' 'Let the computer cool down before starting more work.' "heat/$($hot.ts)" @() $hot.ts }
  $hosts = @{}
  foreach ($sample in $Samples.network | Where-Object { $_.ts -ge $Now.AddHours(-1).ToUnixTimeMilliseconds() } | Sort-Object ts -Descending) {
    foreach ($endpoint in $sample.endpoints) {
      if (-not $endpoint.host -or $endpoint.host -eq '127.0.0.1') { continue }
      if (-not $hosts.ContainsKey($endpoint.host)) { $hosts[$endpoint.host] = [Collections.Generic.List[object]]::new() }
      $checks = $hosts[$endpoint.host]
      if (-not $checks.Count -or -not $checks[-1].reachable) { $checks.Add(@{ ts = $sample.ts; reachable = Test-CrewEndpointReachable $endpoint }) }
    }
  }
  foreach ($hostname in $hosts.Keys) {
    $checks = $hosts[$hostname]
    if ($checks.Count -ge 2 -and -not $checks[0].reachable -and -not $checks[1].reachable) {
      $onset = if ($checks[-1].reachable) { $checks[-2].ts } else { $checks[-1].ts }
      & $emit 'network' $null 'warning' 'A service could not be reached' "The last two checks could not reach $hostname." "$hostname/$onset" @() $onset
    }
  }
  if ($IsWindows -and $Samples.telemetry -and $Samples.heartbeat -eq 'not registered') {
    & $emit 'collector' $null 'info' 'Background measurements are not scheduled' 'The repair command can set up regular measurements.' 'not registered' @() $nowTs $null 'Set up measurements' 'crew doctor -Fix'
  }
  return $alerts.ToArray()
}

function Test-CrewEndpointReachable($Endpoint) {
  return ($Endpoint.status -ge 100 -and $Endpoint.status -lt 500)
}

function Get-CrewProjectSummary($Projects, $Jobs, $Alerts, [DateTimeOffset]$Now) {
  $weekAgo = $Now.AddDays(-7).ToUnixTimeMilliseconds(); $monthAgo = $Now.AddDays(-30).ToUnixTimeMilliseconds()
  $byProject = @{}; foreach ($group in $Jobs | Group-Object { $_.projectId }) { $byProject[$group.Name] = $group.Group }
  foreach ($project in $Projects) {
    $rows = @($byProject[$project.id] | Where-Object { $_ })
    $health = Get-CrewProjectHealth -Project $project -Jobs $rows -Alerts $Alerts -MonthAgo $monthAgo
    foreach ($field in $health.Keys) { $project[$field] = $health[$field] }
    $daily = [ordered]@{}
    for ($offset = 6; $offset -ge 0; $offset--) {
      $day = $Now.Date.AddDays(-$offset).ToString('yyyy-MM-dd'); $daily[$day] = @{ day = $day; done = 0; failed = 0; other = 0 }
    }
    $stats = @{ tasks = 0; done = 0; failed = 0; refused = 0; running = 0; queued = 0; needsReview = 0
      accepted = 0; acceptedWithFixes = 0; rejected = 0; tokens = 0; medianMs = $null; daily = @($daily.Values) }
    $times = [Collections.Generic.List[double]]::new(); $last = $null; $running = $false
    foreach ($job in $rows) {
      $ts = $job.endTs ?? $job.startTs ?? $job.queuedTs
      if ($ts -gt $last) { $last = $ts }
      if ($job.status -eq 'running') { $running = $true }
      if ($ts -lt $weekAgo) { continue }
      $stats.tasks++; $stats.tokens += $job.tokens
      $status = if ($job.status -in 'failed', 'lost', 'timeout') { 'failed' } else { $job.status }
      if ($status -in 'done', 'failed', 'refused', 'running', 'queued') { $stats[$status]++ }
      if ($job.needsReview -and -not $job.verdict) { $stats.needsReview++ }
      switch ($job.verdict.result) { 'accepted' { $stats.accepted++ }; 'accepted-with-fixes' { $stats.acceptedWithFixes++ }; 'rejected' { $stats.rejected++ } }
      if ($status -eq 'done' -and $null -ne $job.durationSec) { $times.Add($job.durationSec * 1000) }
      $day = [DateTimeOffset]::FromUnixTimeMilliseconds($ts).ToLocalTime().ToString('yyyy-MM-dd')
      if ($daily.Contains($day)) { $bucket = if ($status -in 'done', 'failed') { $status } else { 'other' }; $daily[$day][$bucket]++ }
    }
    $stats.medianMs = Get-CrewQuantile $times 0.5
    $project.stats = $stats; $project.lastActivityTs = $last
    $project.activity = if ($running) { 'running' } elseif ($last -ge $weekAgo) { 'active' } elseif ($last -ge $monthAgo) { 'quiet' } else { 'dormant' }
    if ($null -eq $project.archived) { $project.archived = $last -lt $weekAgo -and $true -notin $project.locations.exists }
    $project
  }
}

function Get-CrewEventView([string]$Since, [string]$ProjectId, [string]$JobId, [int]$Limit = 300) {
  $records = @(Read-CrewJobs); $model = Get-CrewProjectModel $records
  $names = @{}; foreach ($record in $records) { if ($record.id) { $names[$record.id] = $record.name } }
  $cutoff = Get-CrewAnalyticsCutoff $Since ([DateTimeOffset]::UtcNow)
  $events = @(Read-CrewAnalyticsStream 'events' $cutoff | Where-Object {
    (-not $JobId -or $_.jobId -ceq $JobId) -and (-not $ProjectId -or ($model.jobs[[string]$_.jobId] ?? 'unassigned') -ceq $ProjectId)
  } | Sort-Object -Property ts -Descending -Stable)
  return @{ total = $events.Count; truncated = $events.Count -gt $Limit; events = @(foreach ($entry in $events | Select-Object -First $Limit) {
    $entry.projectId = $model.jobs[[string]$entry.jobId] ?? 'unassigned'; $entry.jobName = $names[[string]$entry.jobId]
    Protect-CrewControlRoomValue $entry
  }) }
}
