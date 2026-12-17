$script:CrewReviewIdPattern = '[0-9]{4}-[0-9]{6}-[0-9a-f]{4}'

# Applying patches stays off until it is switched on in crew.json (controlRoom.applyPatches).
function Test-CrewApplyEnabled($Cfg) { return $Cfg.controlRoom.applyPatches -eq $true }

function Get-CrewReviewRecord([string]$JobId) {
  if ($JobId -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9_-]*\z') { return }
  $folder = Join-Path $script:RunsDir $JobId
  foreach ($path in $script:RunsDir, $folder, (Join-Path $folder 'job.json')) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
  }
  if ($item.PSIsContainer) { return }
  $job = Get-Content -LiteralPath $item.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -DateKind String
  if ($job.id -eq $JobId) { @{ job = $job; path = $item.FullName; folder = $folder } }
}

function Set-CrewVerdict([string]$JobId, [string]$Result, [string]$Reason, [bool]$TestsPassed, $Cfg) {
  if ($Result -notin 'accepted', 'accepted-with-fixes', 'rejected') { return @{ error = 'Result must be accepted, accepted-with-fixes, or rejected.'; status = 400 } }
  $lock = Enter-CrewLock -Name registry -TimeoutMs 30000
  try {
    $record = Get-CrewReviewRecord $JobId
    if (-not $record) { return @{ error = 'Unknown job ID.'; status = 404 } }
    $job = $record.job
    if ($job.status -in 'starting', 'running', 'queued') {
      return @{ error = "Cannot record a verdict while the job is $($job.status); wait until it finishes."; status = 409 }
    }
    $job.verdict = @{ result = $Result.ToLowerInvariant(); reason = $Reason; testsPassed = $TestsPassed; ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
    Write-CrewFileAtomic -Path $record.path -Text ($job | ConvertTo-Json -Depth 100)
    Write-CrewEvent -JobId $JobId -Type 'job.reviewed' -Fields @{
      result = $job.verdict.result; testsPassed = $TestsPassed; reasonCode = $(if ($Reason) { 'provided' } else { 'none' })
    } -Cfg $Cfg
    return @{ job = $job }
  } finally { Exit-CrewLock $lock }
}

function Invoke-CrewReviewGit([string]$Folder, [string[]]$Arguments, [byte[]]$Patch, [switch]$Isolated, [scriptblock]$BeforeInput) {
  $start = [Diagnostics.ProcessStartInfo]::new((Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source)
  $start.WorkingDirectory = $Folder; $start.UseShellExecute = $false; $start.CreateNoWindow = $true
  $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true; $start.RedirectStandardInput = $true
  $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
  $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false, $true)
  foreach ($key in @($start.Environment.Keys)) { if ($key -like 'GIT_*') { $null = $start.Environment.Remove($key) } }
  $start.Environment['GIT_TERMINAL_PROMPT'] = '0'; $start.Environment['GIT_OPTIONAL_LOCKS'] = '0'
  $start.Environment['GIT_LITERAL_PATHSPECS'] = '1'; $start.Environment['GIT_NO_LAZY_FETCH'] = '1'
  if ($Isolated) { $start.Environment['GIT_CEILING_DIRECTORIES'] = [IO.Path]::GetDirectoryName($Folder) }
  foreach ($argument in @('-c', "core.hooksPath=$(if ($IsWindows) { 'NUL' } else { '/dev/null' })", '-c', 'core.fsmonitor=false',
      '-c', 'core.trustctime=true', '-c', 'core.checkStat=default', '-c', 'apply.ignoreWhitespace=false',
      '-c', 'core.protectNTFS=true', '-c', 'core.protectHFS=true') + $Arguments) { $start.ArgumentList.Add($argument) }
  $process = [Diagnostics.Process]::Start($start)
  try {
    $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    if ($BeforeInput) { & $BeforeInput $process }
    try {
      if ($Patch) {
        $write = $process.StandardInput.BaseStream.WriteAsync($Patch, 0, $Patch.Length)
        if (-not $write.Wait(5000)) { throw [TimeoutException]::new() }
      }
    } catch [AggregateException] { if (-not $process.HasExited) { throw } }
    $process.StandardInput.Close()
    if (-not $process.WaitForExit(5000) -or -not $stdout.Wait(1000) -or -not $stderr.Wait(1000)) { throw [TimeoutException]::new() }
    return @{ code = $process.ExitCode; text = $stdout.Result }
  } finally {
    try { if (-not $process.HasExited) { $process.Kill($true); $null = $process.WaitForExit(5000) } }
    finally { $process.Dispose() }
  }
}

function Get-CrewReviewHash([byte[]]$Bytes) {
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Test-CrewReviewPath([string]$Path) {
  if (-not $Path -or $Path -match '[\\:"<>|?*\x00-\x1f\x7f]' -or [IO.Path]::IsPathRooted($Path)) { return $false }
  foreach ($part in $Path.Split('/')) {
    if (-not $part -or $part -in '.', '..', '.git' -or $part -match '[. ]$|~[0-9]|^(?:CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³])(?:\.|$)') { return $false }
  }
  return $true
}

function Read-CrewReviewPatch([byte[]]$Bytes) {
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
  if ($text.Contains([char]0) -or -not $text.EndsWith([char]10)) { throw [ArgumentException]::new() }
  $files = [Collections.Generic.List[object]]::new(); $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $file = $null; $oldLeft = $newLeft = 0; $secret = $false
  foreach ($raw in $text.Substring(0, $text.Length - 1).Split([char]10)) {
    $line = $raw.TrimEnd([char]13)
    if ($oldLeft -or $newLeft) {
      if ($line -ceq '\ No newline at end of file') { continue }
      if (-not $raw.Length -or $raw[0] -notin ' ', '+', '-') { throw [ArgumentException]::new() }
      if ($raw[0] -ne '+') { $oldLeft-- }
      if ($raw[0] -ne '-') { $newLeft-- }
      if ($oldLeft -lt 0 -or $newLeft -lt 0) { throw [ArgumentException]::new() }
      if ($raw[0] -eq '+') {
        $file.added++
        if (-not $secret -and (Get-CrewSecretMatch -Text $line.Substring(1) -CheckEntropy:($file.path -match '(?:^|/)(?:\.env(?:\.[^/]*)?|[^/]+\.env)$'))) { $secret = $true }
      } elseif ($raw[0] -eq '-') { $file.removed++ }
      continue
    }
    if ($line -cmatch '^diff --git a/(.+) b/(.+)$' -and [regex]::Matches($line, ' b/').Count -eq 1) {
      $oldPath = $Matches[1]; $newPath = $Matches[2]
      if (-not (Test-CrewReviewPath $oldPath) -or -not (Test-CrewReviewPath $newPath) -or
          -not $paths.Add($oldPath) -or ($oldPath -cne $newPath -and -not $paths.Add($newPath))) { throw [ArgumentException]::new() }
      $file = @{ old = $oldPath; path = $newPath; added = 0; removed = 0; oldHeader = $false; newHeader = $false; hunks = $false; movedFrom = ''; movedTo = '' }
      $files.Add($file)
    } elseif (-not $file) { throw [ArgumentException]::new() }
    elseif ($line -cmatch '^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@(?: .*)?$' -and $file.oldHeader -and $file.newHeader) {
      $oldLeft = if ($Matches.ContainsKey(1)) { [int]$Matches[1] } else { 1 }
      $newLeft = if ($Matches.ContainsKey(2)) { [int]$Matches[2] } else { 1 }
      $file.hunks = $true
    } elseif ($line -ceq '\ No newline at end of file' -and $file.hunks) { continue }
    elseif (-not $file.hunks -and -not $file.oldHeader -and $line -cmatch '^(?:index [0-9a-f]+\.\.[0-9a-f]+(?: 100(?:644|755))?|(?:old mode|new mode|new file mode|deleted file mode) 100(?:644|755)|(?:dis)?similarity index \d{1,3}%)$') { continue }
    elseif (-not $file.hunks -and -not $file.oldHeader -and $line -cmatch '^(rename|copy) (from|to) (.+)$') {
      $kind = $Matches[1]; $side = $Matches[2]; $name = $Matches[3]
      if ($side -eq 'from' -and $name -ceq $file.old -and -not $file.movedFrom) { $file.movedFrom = $kind }
      elseif ($side -eq 'to' -and $name -ceq $file.path -and -not $file.movedTo) { $file.movedTo = $kind }
      else { throw [ArgumentException]::new() }
    } elseif (-not $file.oldHeader -and ($line.TrimEnd([char]9) -cin "--- a/$($file.old)", '--- /dev/null')) { $file.oldHeader = $true }
    elseif ($file.oldHeader -and -not $file.newHeader -and ($line.TrimEnd([char]9) -cin "+++ b/$($file.path)", '+++ /dev/null')) { $file.newHeader = $true }
    else { throw [ArgumentException]::new() }
  }
  if ($oldLeft -or $newLeft -or -not $files.Count) { throw [ArgumentException]::new() }
  foreach ($file in $files) {
    if ($file.oldHeader -ne $file.newHeader -or $file.movedFrom -cne $file.movedTo -or
        ($file.old -cne $file.path -and -not $file.movedFrom)) { throw [ArgumentException]::new() }
  }
  return @{ files = $files.ToArray(); paths = @($paths); secret = $secret }
}

function Test-CrewReviewPatchInventory([string]$Folder, $Patch, [byte[]]$Bytes) {
  foreach ($reverse in $false, $true) {
    $arguments = @('apply', '--numstat', '-z')
    if ($reverse) { $arguments += '-R' }
    $probe = Invoke-CrewReviewGit -Folder $Folder -Arguments ($arguments + '-') -Patch $Bytes
    if ($probe.code) { return $false }
    # Git lists the files in reverse order for -R, so compare them as a set.
    $actual = [Collections.Generic.HashSet[string]]::new([string[]]$probe.text.TrimEnd([char]0).Split([char]0), [StringComparer]::Ordinal)
    $expected = [string[]]@(foreach ($file in $Patch.files) {
      $(if ($reverse) { $file.removed, $file.added, $file.old } else { $file.added, $file.removed, $file.path }) -join [char]9
    })
    if (-not $actual.SetEquals($expected)) { return $false }
  }
  return $true
}

function Get-CrewReviewEntry([string]$Path) {
  try { return [IO.File]::GetAttributes($Path) }
  catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return }
}

function Get-CrewReviewTarget([string]$Folder, [string]$Path, [switch]$Directory) {
  if (-not (Test-CrewReviewPath $Path)) { throw [ArgumentException]::new() }
  $parts = $Path.Split('/'); $target = $Folder
  for ($index = 0; $index -lt $parts.Count; $index++) {
    $target = [IO.Path]::Combine($target, $parts[$index]); $attributes = Get-CrewReviewEntry $target
    if ($null -eq $attributes) { continue }
    $wantDirectory = $Directory -or $index -lt ($parts.Count - 1)
    if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or $wantDirectory -ne [bool]($attributes -band [IO.FileAttributes]::Directory)) { throw [IO.IOException]::new() }
    if ($wantDirectory -and $null -ne (Get-CrewReviewEntry (Join-Path $target '.git'))) { throw [IO.IOException]::new() }
  }
  return $target
}

function Get-CrewReviewFile([string]$Path) {
  $attributes = Get-CrewReviewEntry $Path
  if ($null -eq $attributes) { return @{ hash = $null; mode = $null } }
  if ($attributes -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint)) { throw [IO.IOException]::new() }
  $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
  try { $hash = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($stream)) }
  finally { $stream.Dispose() }
  $mode = if ($IsWindows) { [int]($attributes -band [IO.FileAttributes]::ReadOnly) } else { [int][IO.File]::GetUnixFileMode($Path) }
  return @{ hash = $hash; mode = $mode }
}

function Test-CrewReviewFile($Before, $After) {
  return $Before.hash -ceq $After.hash -and $Before.mode -eq $After.mode
}

function Copy-CrewReviewFile([string]$Source, [string]$Destination, [int]$Mode) {
  $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Destination))
  $reader = [IO.File]::Open($Source, 'Open', 'Read', 'ReadWrite')
  try {
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = 'CreateNew'; $options.Access = 'Write'; $options.Share = 'None'
    if (-not $IsWindows) { $options.UnixCreateMode = [IO.UnixFileMode]($Mode -band 511) }
    $writer = [IO.File]::Open($Destination, $options)
    try { $reader.CopyTo($writer); $writer.Flush($true) } finally { $writer.Dispose() }
  } finally { $reader.Dispose() }
  if ($IsWindows) { if ($Mode) { [IO.File]::SetAttributes($Destination, [IO.FileAttributes]::ReadOnly) } }
  else { [IO.File]::SetUnixFileMode($Destination, [IO.UnixFileMode]$Mode) }
}

function Get-CrewReviewRepository($Job) {
  if (-not $Job.gitTop -or -not [IO.Path]::IsPathFullyQualified($Job.gitTop) -or -not [IO.Directory]::Exists($Job.gitTop)) { return 'repo-missing' }
  for ($dir = [IO.DirectoryInfo]::new($Job.gitTop); $dir; $dir = $dir.Parent) {
    if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'repo-changed' }
  }
  $metadata = Get-CrewReviewEntry (Join-Path $Job.gitTop '.git')
  if ($null -eq $metadata -or ($metadata -band [IO.FileAttributes]::ReparsePoint)) { return 'repo-changed' }
  $probe = Invoke-CrewReviewGit $Job.gitTop @('rev-parse', '--show-toplevel')
  if ($probe.code -or (Get-CrewProjectPathKey $probe.text.TrimEnd([char]13, [char]10)) -cne (Get-CrewProjectPathKey $Job.gitTop) -or
      $Job.baseCommit -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -or
      (Invoke-CrewReviewGit $Job.gitTop @('cat-file', '-e', "$($Job.baseCommit)^{commit}")).code) { return 'repo-changed' }
  if ($Job.projectKey) {
    $origin = Invoke-CrewReviewGit $Job.gitTop @('config', '--get-all', 'remote.origin.url')
    $remotes = @($origin.text.TrimEnd([char]13, [char]10) -split '\r?\n')
    if ($origin.code -notin 0, 1 -or $remotes.Count -ne 1 -or
        (Get-CrewProjectKey -Path $Job.gitTop -Remote (ConvertTo-CrewRemote $remotes[0])) -cne $Job.projectKey) { return 'repo-changed' }
  }
}

function Get-CrewReviewProtectedPath([string]$Repo) {
  $metadata = Invoke-CrewReviewGit $Repo @('rev-parse', '--path-format=absolute', '--git-dir', '--git-common-dir')
  $paths = $metadata.text.TrimEnd([char]13, [char]10) -split '\r?\n'
  if ($metadata.code -or $paths.Count -ne 2) { throw [IO.IOException]::new() }
  foreach ($path in @($script:RunsDir, (Join-Path $script:CrewDir 'locks')) + $paths) {
    if (-not [IO.Path]::IsPathFullyQualified($path)) { throw [IO.IOException]::new() }
    Get-CrewProjectPathKey $path
  }
}

function Test-CrewReviewProtectedPath([string]$Path, [string[]]$Protected) {
  $key = Get-CrewProjectPathKey $Path
  foreach ($root in $Protected) {
    if ($key -ceq $root -or $key.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)) { return $true }
  }
  return $false
}

function Get-CrewReviewJournal([string]$RepoKey) {
  foreach ($folder in Get-ChildItem -LiteralPath $script:RunsDir -Directory -Force -ErrorAction Stop) {
    if ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
    $journal = Join-Path $folder.FullName 'apply-journal'
    $attributes = Get-CrewReviewEntry $journal
    if ($null -eq $attributes) { continue }
    $record = try { Get-CrewReviewRecord $folder.Name } catch { }
    $manifest = $null
    if (($attributes -band [IO.FileAttributes]::Directory) -and -not ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
      try {
        $manifestPath = Get-CrewReviewTarget $journal 'manifest.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -DateKind String
      } catch { }
    }
    if ($record.job.gitTop -and (Get-CrewProjectPathKey $record.job.gitTop) -cne $RepoKey -and
        (-not $manifest.repo -or (Get-CrewProjectPathKey $manifest.repo) -cne $RepoKey)) { continue }
    return @{ folder = $journal; record = $record; manifest = $manifest }
  }
}

function Test-CrewReviewWriter([string]$Folder) {
  try {
    if ((Get-CrewReviewEntry $Folder) -band [IO.FileAttributes]::ReparsePoint) { return $true }
    $path = Get-CrewReviewTarget $Folder 'writer.json'
    if ($null -eq (Get-CrewReviewEntry $path)) { return $false }
    $writer = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable
    if ($writer.id -le 0 -or $writer.started -le 0) { return $true }
    $process = Get-Process -Id $writer.id -ErrorAction SilentlyContinue
    return $process -and $process.StartTime.ToUniversalTime().Ticks -eq $writer.started
  } catch { return $true }
}

function Set-CrewReviewBlock($View, [string]$Code, [string]$Message) {
  $View.state = 'blocked'; $View.canUndo = $false
  $View.blockers += @{ code = $Code; message = $Message }
}

function Get-CrewReviewCheck($Record, [string]$Action = 'apply') {
  $job = $Record.job; $repo = $job.gitTop
  $view = @{ state = 'blocked'; patchHash = $null; repo = $repo; branch = $null; sourceBranch = $job.sourceBranch;
    files = @(); blockers = @(); warnings = @(); canUndo = $false }
  $check = @{ view = $view }
  if ($job.status -ne 'done') { Set-CrewReviewBlock $view 'not-finished' -Message 'Wait for the task to finish successfully.'; return $check }
  if ($job.mode -ne 'write') { Set-CrewReviewBlock $view 'not-a-patch' -Message 'Only finished write tasks have a patch to apply.'; return $check }
  try {
    $repoProblem = Get-CrewReviewRepository $job
    if ($repoProblem) {
      Set-CrewReviewBlock $view $repoProblem -Message 'Open the original repository at the recorded folder, with its original history and origin.'
      return $check
    }
    $branch = Invoke-CrewReviewGit $repo @('symbolic-ref', '--quiet', '--short', 'HEAD')
    if ($branch.code -notin 0, 1) { throw [IO.IOException]::new() }
    if ($branch.code -eq 0) { $view.branch = $branch.text.TrimEnd([char]13, [char]10) }
    $repoKey = Get-CrewProjectPathKey $repo
    $check.journal = Get-CrewReviewJournal $repoKey
    $busy = $false
    foreach ($folder in Get-ChildItem -LiteralPath $script:RunsDir -Directory -ErrorAction Stop) {
      $candidate = (Get-CrewReviewRecord $folder.Name).job
      if ($candidate.mode -eq 'write-inplace' -and $candidate.gitTop -and (Get-CrewProjectPathKey $candidate.gitTop) -ceq $repoKey -and (Test-JobAlive $candidate)) { $busy = $true; break }
    }
    if ($busy) { Set-CrewReviewBlock $view 'busy' -Message 'Wait for the task editing this repository to finish.' }
    if ($check.journal) {
      if (-not $busy -and (Test-CrewReviewWriter $check.journal.folder)) {
        $busy = $true; Set-CrewReviewBlock $view 'busy' -Message 'The interrupted Git process may still be writing. Wait and check again.'
      }
      $view.state = 'recovery'; $view.patchHash = $check.journal.manifest.patchHash
      $view.canRecover = -not $busy -and $view.patchHash -cmatch '\A[0-9a-f]{64}\z' -and $null -ne $check.journal.record
      $view.blockers += @{ code = 'recovery'; message = 'An earlier change was interrupted. Restore your files before applying another patch.' }
      if (-not $view.canRecover -and -not $busy) { $view.blockers += @{ code = 'does-not-fit'; message = 'The saved recovery information could not be read. Inspect the saved journal before continuing.' } }
      return $check
    }
    $patchPath = Join-Path $Record.folder 'changes.patch'; $patchFlags = Get-CrewReviewEntry $patchPath
    if ($null -eq $patchFlags -or ($patchFlags -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory))) {
      Set-CrewReviewBlock $view 'not-a-patch' -Message 'There is no regular patch file for this task.'; return $check
    }
    $reader = [IO.BinaryReader]::new([IO.File]::Open($patchPath, 'Open', 'Read', 'Read'))
    try { $check.bytes = $reader.ReadBytes(5MB + 1) } finally { $reader.Dispose() }
    if (-not $check.bytes.Length -or $check.bytes.Length -gt 5MB) {
      Set-CrewReviewBlock $view 'not-a-patch' -Message 'The patch is empty or exceeds 5 MiB. Review a smaller patch instead.'; return $check
    }
    $view.patchHash = Get-CrewReviewHash $check.bytes
    if (@($job.blockedSecrets | Where-Object { $null -ne $_ }).Count) {
      Set-CrewReviewBlock $view 'secret' -Message 'The patch may contain a secret. Remove it and generate a new patch.'; return $check
    }
    try { $patch = Read-CrewReviewPatch $check.bytes }
    catch {
      Set-CrewReviewBlock $view 'does-not-fit' -Message 'The patch uses unsafe paths, unsupported file types, or an unsupported format. Review and regenerate a plain-text patch.'
      return $check
    }
    if ($patch.secret) { Set-CrewReviewBlock $view 'secret' -Message 'The patch may contain a secret. Remove it and generate a new patch.'; return $check }
    if (-not (Test-CrewReviewPatchInventory $repo $patch -Bytes $check.bytes) -or ($patch.paths -match '(?:^|/)\.gitattributes$')) { throw [IO.IOException]::new() }
    $check.paths = $patch.paths
    $view.files = @($patch.files | ForEach-Object { @{ path = $_.path; oldPath = $_.old; added = $_.added; removed = $_.removed } })
    $protected = @(Get-CrewReviewProtectedPath $repo)
    foreach ($path in $patch.paths) {
      if (Test-CrewReviewProtectedPath (Get-CrewReviewTarget $repo $path) $protected) { throw [IO.IOException]::new() }
    }
    foreach ($warning in @(
      @('out-of-scope', [bool]$job.outOfScope, 'Some files were outside the task scope. Review the file list carefully.'),
      @('encoding', [bool]$job.encodingBroken, 'The task reported an encoding problem. Check the affected files.'),
      @('large-deletes', [bool]$job.largeDeletes, 'The task reported large deletions. Check that they are intended.'),
      @('not-reviewed', -not $job.verdict.result, 'No verdict was recorded. Review the patch before applying it.'),
      @('other-branch', ($job.sourceBranch -and $job.sourceBranch -cne $view.branch), 'The current branch differs from the source branch. Switch branches yourself if needed.'),
      @('rejected', ($job.verdict.result -eq 'rejected'), 'This task was sent back. Make sure you still want its changes.'))) {
      if ($warning[1]) { $view.warnings += @{ code = $warning[0]; message = $warning[2] } }
    }
    if ($busy) { return $check }
    $wasApplied = $job.applied.action -ceq 'apply' -and $job.applied.patchHash -ceq $view.patchHash
    $check.gitArgs = @('apply', '--whitespace=nowarn')
    if ($wasApplied) { $check.gitArgs += '-R' }
    $statusArgs = @('status', '--porcelain=v1', '-z', '--no-renames', '--untracked-files=all', '--ignored=matching', '--ignore-submodules=none', '--')
    $check.statusArgs = $statusArgs + $patch.paths
    $index = Invoke-CrewReviewGit $repo (@('ls-files', '-v', '-z', '--') + $patch.paths)
    $attrs = Invoke-CrewReviewGit $repo (@('check-attr', '-z', 'filter', 'working-tree-encoding', '--') + $patch.paths)
    if ($index.code -or $attrs.code) { throw [IO.IOException]::new() }
    $attributeParts = $attrs.text.Split([char]0)
    for ($indexOffset = 2; $indexOffset -lt $attributeParts.Count; $indexOffset += 3) {
      if ($attributeParts[$indexOffset] -cnotin 'unspecified', 'unset') { throw [IO.IOException]::new() }
    }
    $work = Invoke-CrewReviewGit $repo $check.statusArgs
    if ($work.code) { throw [IO.IOException]::new() }
    $unreliable = $index.text -cmatch '(?:^|\x00)[a-zS] '
    $dirty = if ($wasApplied) { $work.text -match '(?:^|\x00)[^ ?!]. ' } else { [bool]$work.text }
    if ($dirty -or $unreliable) {
      Set-CrewReviewBlock $view 'dirty' -Message 'A patch file has changes or cannot be checked reliably. Review its Git status before continuing.'
      if (-not $wasApplied -or $Action -eq 'undo') { return $check }
    }
    $fit = Invoke-CrewReviewGit -Folder $repo -Arguments ($check.gitArgs + @('--check', '-')) -Patch $check.bytes
    if ($wasApplied) {
      $view.state = 'applied'
      $unchanged = $null -ne $job.appliedFiles -and $job.appliedFiles.Count -eq $patch.paths.Count
      foreach ($path in $patch.paths) {
        if (-not $unchanged -or -not $job.appliedFiles[$path] -or
            -not (Test-CrewReviewFile $job.appliedFiles[$path] (Get-CrewReviewFile (Get-CrewReviewTarget $repo $path)))) { $unchanged = $false; break }
      }
      $check.undo = Get-CrewReviewUndo $Record $repoKey -Hash $view.patchHash
      $view.canUndo = -not $dirty -and -not $unreliable -and -not $fit.code -and $unchanged -and $null -ne $check.undo
      if (-not $view.canUndo -and -not $view.blockers.Count) {
        $view.blockers += @{ code = 'does-not-fit'; message = 'The applied files no longer match. Review or undo your changes manually.' }
      }
    } elseif ($fit.code) { Set-CrewReviewBlock $view 'does-not-fit' -Message 'The patch does not fit this working folder. Review the patch and the current branch.' }
    else {
      $head = Invoke-CrewReviewGit $repo @('rev-parse', '--verify', 'HEAD')
      if ($head.code) { throw [IO.IOException]::new() }
      $check.head = $head.text
      $view.confirmation = Get-CrewReviewHash ([Text.Encoding]::UTF8.GetBytes((@($repoKey, $job.projectKey, $view.branch, $head.text, $view.patchHash) | ConvertTo-Json -Compress)))
      $view.state = 'ready'
    }
  } catch { Set-CrewReviewBlock $view 'does-not-fit' -Message 'The patch, paths or working folder could not be verified safely. Inspect them before continuing.' }
  return $check
}

function Remove-CrewReviewDirectory([string]$Run, [string]$Folder) {
  $resolved = [IO.Path]::GetFullPath($Folder)
  if ([IO.Path]::GetDirectoryName($resolved) -cne [IO.Path]::GetFullPath($Run) -or
      [IO.Path]::GetFileName($resolved) -cnotmatch '\A\.apply-(?:work|prepare|retired)-[0-9a-f]{32}\z') { throw [ArgumentException]::new() }
  $attributes = Get-CrewReviewEntry $resolved
  if ($null -ne $attributes -and -not ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
    Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction Stop
  }
}

function Initialize-CrewReviewStorage {
  if ('CrewReviewStorage' -as [type]) { return }
  Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class CrewReviewStorage {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
  private static extern bool MoveFileExW(string source, string destination, uint flags);
  [DllImport("libc", SetLastError = true)]
  private static extern int open([MarshalAs(UnmanagedType.LPUTF8Str)] string path, int flags);
  [DllImport("libc", SetLastError = true)]
  private static extern int fsync(int descriptor);
  [DllImport("libc")]
  private static extern int close(int descriptor);

  public static void MoveDurably(string source, string destination) {
    if (!MoveFileExW(source, destination, 8)) throw new Win32Exception(Marshal.GetLastWin32Error());
  }

  public static void SyncDirectory(string path) {
    int descriptor = open(path, 0);
    if (descriptor < 0) throw new Win32Exception(Marshal.GetLastWin32Error());
    try {
      if (fsync(descriptor) != 0) throw new Win32Exception(Marshal.GetLastWin32Error());
    } finally { close(descriptor); }
  }
}
'@ -ErrorAction Stop
}

function Move-CrewReviewJournal([string]$Source, [string]$Destination) {
  Initialize-CrewReviewStorage
  if ($IsWindows) { [CrewReviewStorage]::MoveDurably($Source, $Destination) }
  else { [IO.Directory]::Move($Source, $Destination) }
}

function Close-CrewReviewJournal([string]$Run) {
  $retired = Join-Path $Run ('.apply-retired-' + [guid]::NewGuid().ToString('N'))
  Move-CrewReviewJournal (Join-Path $Run 'apply-journal') $retired
  if (-not $IsWindows) {
    try { [CrewReviewStorage]::SyncDirectory($Run) }
    catch { Move-CrewReviewJournal $retired (Join-Path $Run 'apply-journal'); throw }
  }
  try { Remove-CrewReviewDirectory $Run $retired } catch { }
}

# Keep the saved originals after an apply: undo puts those exact bytes back instead of asking git to rebuild them.
function Save-CrewReviewUndo([string]$Run) {
  $undo = Join-Path $Run 'apply-undo'
  if ($null -ne (Get-CrewReviewEntry $undo)) {
    $retired = Join-Path $Run ('.apply-retired-' + [guid]::NewGuid().ToString('N'))
    Move-CrewReviewJournal $undo $retired
    try { Remove-CrewReviewDirectory $Run $retired } catch { }
  }
  Move-CrewReviewJournal (Join-Path $Run 'apply-journal') $undo
  if (-not $IsWindows) { [CrewReviewStorage]::SyncDirectory($Run) }
}

function Get-CrewReviewUndo($Record, [string]$RepoKey, [string]$Hash) {
  $folder = Join-Path $Record.folder 'apply-undo'
  $attributes = Get-CrewReviewEntry $folder
  if ($null -eq $attributes -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
  try { $manifest = Get-Content -LiteralPath (Get-CrewReviewTarget $folder 'manifest.json') -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -DateKind String } catch { return }
  if ($manifest.patchHash -ceq $Hash -and $manifest.jobId -ceq $Record.job.id -and (Get-CrewProjectPathKey $manifest.repo) -ceq $RepoKey) {
    return @{ folder = $folder; manifest = $manifest }
  }
}

# The saved copies become the journal again first, so an undo that is cut off is offered for recovery like any other change.
function Invoke-CrewReviewUndo($Record, $Check) {
  $view = $Check.view; $journal = @{ folder = (Join-Path $Record.folder 'apply-journal'); record = $Record; manifest = $Check.undo.manifest }
  Initialize-CrewReviewStorage
  try { Move-CrewReviewJournal $Check.undo.folder $journal.folder }
  catch { Set-CrewReviewBlock $view 'does-not-fit' -Message 'The saved copies could not be opened. Nothing was changed.'; return $false }
  try {
    if (-not $IsWindows) { [CrewReviewStorage]::SyncDirectory($Record.folder) }
    $view.conflicts = @(Restore-CrewReviewJournal $journal -Interrupted)
    if (-not $view.conflicts.Count) {
      Save-CrewReviewAction $Record 'undo' -Hash $view.patchHash
      Close-CrewReviewJournal $Record.folder
      return $true
    }
  } catch { $view.conflicts = @(@{ message = 'The undo could not be completed or verified. Keep the saved copies for recovery.' }) }
  $view.state = 'recovery'; $view.canRecover = $true; $view.canUndo = $false
  $view.blockers += @{ code = 'recovery'; message = 'The undo was interrupted. Restore your files before trying again.' }
  return $false
}

function Restore-CrewReviewJournal($Journal, [switch]$Interrupted) {
  $manifest = $Journal.manifest; $folder = $Journal.folder; $repo = $manifest.repo
  $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ($manifest.version -ne 1 -or -not $manifest.files.Count) { throw [IO.InvalidDataException]::new() }
  $protected = @(Get-CrewReviewProtectedPath $repo)
  foreach ($entry in $manifest.files) {
    if (-not (Test-CrewReviewPath $entry.path) -or -not $names.Add($entry.path) -or $entry.backup -cnotmatch '\A[0-9]+\.bak\z') { throw [IO.InvalidDataException]::new() }
    if (Test-CrewReviewProtectedPath (Join-Path $repo $entry.path) $protected) { throw [IO.InvalidDataException]::new() }
    foreach ($snapshot in $entry.before, $entry.after) {
      if ($snapshot -isnot [Collections.IDictionary] -or -not $snapshot.Contains('hash') -or -not $snapshot.Contains('mode') -or
          ($null -ne $snapshot.hash -and ($snapshot.hash -cnotmatch '\A[0-9a-f]{64}\z' -or $snapshot.mode -isnot [int] -and $snapshot.mode -isnot [long] -or
            $snapshot.mode -lt 0 -or $snapshot.mode -gt 4095))) { throw [IO.InvalidDataException]::new() }
    }
    if ($entry.before.hash -and -not (Test-CrewReviewFile $entry.before (Get-CrewReviewFile (Get-CrewReviewTarget $folder $entry.backup)))) { throw [IO.InvalidDataException]::new() }
  }
  foreach ($directory in $manifest.dirs) {
    if (-not (Test-CrewReviewPath $directory.path) -or $directory.existed -isnot [bool] -or
        -not ($manifest.files.path.Where({ $_.StartsWith($directory.path + '/', [StringComparison]::Ordinal) }, 'First').Count)) { throw [IO.InvalidDataException]::new() }
  }
  foreach ($entry in $manifest.files) {
    $backup = if ($entry.before.hash) { Join-Path $folder $entry.backup }
    try {
      $target = Get-CrewReviewTarget $repo $entry.path
      $current = Get-CrewReviewFile $target
      if (Test-CrewReviewFile $entry.before $current) { continue }
      if ($Interrupted -and -not (Test-CrewReviewFile $entry.after $current)) {
        @{ path = $entry.path; savedCopy = $backup; message = 'This file changed after the interruption and was left alone.' }; continue
      }
      if ($backup) {
        $temporary = Join-Path ([IO.Path]::GetDirectoryName($target)) ('.crew-restore-' + [guid]::NewGuid().ToString('N'))
        try {
          Copy-CrewReviewFile $backup $temporary -Mode $entry.before.mode
          if (-not (Test-CrewReviewFile $current (Get-CrewReviewFile $target))) { throw [IO.IOException]::new() }
          [IO.File]::Move($temporary, $target, $true)
        } finally { if ([IO.File]::Exists($temporary)) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue } }
      } else {
        if (-not (Test-CrewReviewFile $current (Get-CrewReviewFile $target))) { throw [IO.IOException]::new() }
        [IO.File]::Delete($target)
      }
      if (-not (Test-CrewReviewFile $entry.before (Get-CrewReviewFile $target))) { throw [IO.IOException]::new() }
    } catch { @{ path = $entry.path; savedCopy = $backup; message = 'This file could not be restored and verified. Keep the saved copy.' } }
  }
  foreach ($directory in ($manifest.dirs | Sort-Object { $_.path.Length } -Descending)) {
    try {
      $target = Get-CrewReviewTarget $repo $directory.path -Directory
      if ($directory.existed) { $null = [IO.Directory]::CreateDirectory($target) }
      elseif ([IO.Directory]::Exists($target) -and -not ([IO.Directory]::EnumerateFileSystemEntries($target) | Select-Object -First 1)) { [IO.Directory]::Delete($target) }
    } catch { @{ path = $directory.path; savedCopy = $null; message = 'This folder could not be restored.' } }
  }
}

# The rehearsal must convert line endings exactly like the real repository, or its result cannot be compared.
function Initialize-CrewReviewScratch([string]$Repo, [string]$Scratch, [string[]]$Paths) {
  if ((Invoke-CrewReviewGit -Folder $Scratch -Arguments @('init', '-q', '--template=') -Isolated).code) { throw [IO.IOException]::new() }
  foreach ($key in 'core.autocrlf', 'core.eol') {
    $setting = Invoke-CrewReviewGit $Repo @('config', '--get', $key)
    if ($setting.code -notin 0, 1) { throw [IO.IOException]::new() }
    if ($setting.code) { continue }
    if ((Invoke-CrewReviewGit -Folder $Scratch -Arguments @('config', $key, $setting.text.Trim()) -Isolated).code) { throw [IO.IOException]::new() }
  }
  $probe = Invoke-CrewReviewGit $Repo (@('check-attr', '-z', 'text', 'eol', '--') + $Paths)
  if ($probe.code) { throw [IO.IOException]::new() }
  $parts = $probe.text.Split([char]0)
  $lines = @(for ($index = 0; $index + 2 -lt $parts.Count; $index += 3) {
    $rule = switch ($parts[$index + 2]) { 'unspecified' { }; 'set' { $parts[$index + 1] }; 'unset' { '-' + $parts[$index + 1] }; default { "$($parts[$index + 1])=$_" } }
    if ($rule) { '"/{0}" {1}' -f ($parts[$index] -replace '[\[\]]', '\\$0'), $rule }
  })
  $info = Join-Path $Scratch '.git' 'info'
  $null = [IO.Directory]::CreateDirectory($info)
  [IO.File]::WriteAllText((Join-Path $info 'attributes'), ($lines -join "`n") + "`n")
}

function Save-CrewReviewAction($Record, [string]$Action, [string]$Hash, $Files) {
  $Record.job.applied = @{ ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); action = $Action; patchHash = $Hash }
  $Record.job.appliedFiles = if ($Action -ceq 'apply') { $Files }
  Write-CrewFileAtomic -Path $Record.path -Text ($Record.job | ConvertTo-Json -Depth 100)
}

function Write-CrewReviewJournalFile([string]$Path, $Data) {
  $bytes = [Text.Encoding]::UTF8.GetBytes(($Data | ConvertTo-Json -Depth 12))
  $stream = [IO.File]::Open($Path, 'CreateNew', 'Write', 'None')
  try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
}

function Invoke-CrewReviewTransaction($Record, $Check) {
  $repo = $Record.job.gitTop; $view = $Check.view; $run = $Record.folder
  $suffix = [guid]::NewGuid().ToString('N')
  $scratch = Join-Path $run ".apply-work-$suffix"; $prepare = Join-Path $run ".apply-prepare-$suffix"
  $journal = @{ folder = (Join-Path $run 'apply-journal'); record = $Record }
  $manifest = @{ version = 1; repo = $repo; jobId = $Record.job.id; patchHash = $view.patchHash; files = @(); dirs = @() }
  $journal.manifest = $manifest; $directories = @{}; $published = $false; $writeStarted = $false
  try {
    foreach ($folder in $scratch, $prepare) {
      if ($IsWindows) { $null = [IO.Directory]::CreateDirectory($folder) }
      else { $null = [IO.Directory]::CreateDirectory($folder, [IO.UnixFileMode]448) }
    }
    foreach ($path in $Check.paths) {
      $target = Get-CrewReviewTarget $repo $path; $before = Get-CrewReviewFile $target
      $backup = "$($manifest.files.Count).bak"
      if ($before.hash) {
        Copy-CrewReviewFile $target (Join-Path $prepare $backup) -Mode $before.mode
        if (-not (Test-CrewReviewFile $before (Get-CrewReviewFile (Join-Path $prepare $backup)))) { throw [IO.IOException]::new() }
        Copy-CrewReviewFile (Join-Path $prepare $backup) (Join-Path $scratch $path) -Mode $before.mode
      }
      $manifest.files += @{ path = $path; before = $before; backup = $backup }
      for ($parent = $path.LastIndexOf('/'); $parent -gt 0; $parent = $parentPath.LastIndexOf('/')) {
        $parentPath = $path.Substring(0, $parent)
        $directories[$parentPath] = @{ path = $parentPath; existed = [IO.Directory]::Exists((Join-Path $repo $parentPath)) }
      }
    }
    $manifest.dirs = @($directories.Values)
    $argsForApply = $Check.gitArgs + '-'
    Initialize-CrewReviewScratch $repo $scratch -Paths $Check.paths
    if ((Invoke-CrewReviewGit -Folder $scratch -Arguments $argsForApply -Patch $Check.bytes -Isolated).code) { throw [IO.IOException]::new() }
    $expected = @{}
    foreach ($entry in $manifest.files) {
      $entry.after = Get-CrewReviewFile (Get-CrewReviewTarget $scratch $entry.path); $expected[$entry.path] = $entry.after
      if (-not (Test-CrewReviewFile $entry.before (Get-CrewReviewFile (Get-CrewReviewTarget $repo $entry.path)))) { throw [IO.IOException]::new() }
    }
    foreach ($file in [IO.Directory]::EnumerateFiles($scratch, '*', [IO.SearchOption]::AllDirectories)) {
      $relative = [IO.Path]::GetRelativePath($scratch, $file).Replace('\', '/')
      if (-not $relative.StartsWith('.git/') -and $relative -cnotin $expected.Keys) { throw [IO.IOException]::new() }
    }
    if (-not ($manifest.files | Where-Object { -not (Test-CrewReviewFile $_.before $_.after) } | Select-Object -First 1)) { throw [IO.IOException]::new() }
    Write-CrewReviewJournalFile (Join-Path $prepare 'manifest.json') $manifest
    Initialize-CrewReviewStorage
    if (-not $IsWindows) { [CrewReviewStorage]::SyncDirectory($prepare) }
    Move-CrewReviewJournal $prepare $journal.folder
    $published = $true
    if (-not $IsWindows) { [CrewReviewStorage]::SyncDirectory($run) }
    $head = Invoke-CrewReviewGit $repo @('rev-parse', '--verify', 'HEAD')
    $branch = Invoke-CrewReviewGit $repo @('symbolic-ref', '--quiet', '--short', 'HEAD')
    if ($head.code -or $head.text -cne $Check.head -or $branch.code -notin 0, 1 -or
        $branch.text.TrimEnd([char]13, [char]10) -cne [string]$view.branch) { throw [IO.IOException]::new() }
    $status = Invoke-CrewReviewGit $repo $Check.statusArgs
    if ($status.code -or $status.text) { throw [IO.IOException]::new() }
    foreach ($entry in $manifest.files) {
      if (-not (Test-CrewReviewFile $entry.before (Get-CrewReviewFile (Get-CrewReviewTarget $repo $entry.path)))) { throw [IO.IOException]::new() }
    }
    $writeStarted = $true
    $applyResult = Invoke-CrewReviewGit -Folder $repo -Arguments $argsForApply -Patch $Check.bytes -BeforeInput {
      param($writer)
      Write-CrewReviewJournalFile (Join-Path $journal.folder 'writer.json') @{ id = $writer.Id; started = $writer.StartTime.ToUniversalTime().Ticks }
    }
    if ($applyResult.code) { throw [IO.IOException]::new() }
    foreach ($entry in $manifest.files) {
      if (-not (Test-CrewReviewFile $entry.after (Get-CrewReviewFile (Get-CrewReviewTarget $repo $entry.path)))) { throw [IO.IOException]::new() }
    }
    Save-CrewReviewAction $Record 'apply' -Hash $view.patchHash -Files $expected
  } catch {
    if ($published -and -not $writeStarted) {
      try { Close-CrewReviewJournal $run; $published = $false } catch { }
    }
    if ($published -and $writeStarted) {
      try {
        if (Test-CrewReviewWriter $journal.folder) { throw [IO.IOException]::new() }
        $view.conflicts = @(Restore-CrewReviewJournal $journal)
      }
      catch { $view.conflicts = @(@{ message = 'The saved journal could not be verified. Keep it for recovery.' }) }
      if (-not $view.conflicts.Count) {
        try { Close-CrewReviewJournal $run; $published = $false } catch { }
      }
    }
    Set-CrewReviewBlock $view 'does-not-fit' -Message $(if ($published) { 'The change was interrupted and needs recovery.' }
      elseif ($view.ContainsKey('conflicts')) { 'The change failed. The original files were restored and verified; nothing changed.' }
      else { 'The change could not be prepared safely. Nothing was written to the repository.' })
    if ($published) { $view.state = 'recovery'; $view.canRecover = $true }
    return $false
  } finally {
    foreach ($folder in $scratch, $prepare) { try { Remove-CrewReviewDirectory $run $folder } catch { } }
  }
  try { Save-CrewReviewUndo $run }
  catch {
    $view.state = 'recovery'; $view.canRecover = $true; $view.canUndo = $false
    $view.blockers += @{ code = 'recovery'; message = 'The change could not be finalized. Restore your files before trying again.' }
    return $false
  }
  return $true
}

function Invoke-CrewReviewAction([string]$JobId, [string]$Action, [string]$Hash, [string]$Confirmation) {
  $initial = Get-CrewReviewRecord $JobId
  if (-not $initial) { throw [Collections.Generic.KeyNotFoundException]::new() }
  $repoKey = Get-CrewProjectPathKey $initial.job.gitTop
  $repoLock = $registryLock = $null
  try {
    $lockKey = Get-CrewReviewHash ([Text.Encoding]::UTF8.GetBytes($repoKey))
    $repoLock = Enter-CrewLock -Name "apply-$lockKey" -TimeoutMs 100
    $registryLock = Enter-CrewLock -Name registry -TimeoutMs 30000
    $record = Get-CrewReviewRecord $JobId
    if (-not $record) { throw [Collections.Generic.KeyNotFoundException]::new() }
    $check = Get-CrewReviewCheck $record $Action; $view = $check.view
    if ((Get-CrewProjectPathKey $record.job.gitTop) -cne $repoKey -or $Hash -cne $view.patchHash) {
      if ($view.state -eq 'recovery') { $view.blockers += @{ code = 'does-not-fit'; message = 'The recovery record changed. Refresh before continuing.' } }
      else { Set-CrewReviewBlock $view 'does-not-fit' -Message 'The patch or repository changed. Refresh the check and review it again.' }
      return @{ status = 409; view = $view }
    }
    if ($Action -ceq 'apply' -and $view.state -eq 'ready' -and $Confirmation -cne $view.confirmation) {
      Set-CrewReviewBlock $view 'does-not-fit' -Message 'The working branch or its revision changed, or the check expired. Check again before confirming.'
      return @{ status = 409; view = $view }
    }
    if ($Action -ceq 'recover' -and $view.state -eq 'recovery' -and $view.canRecover) {
      $journal = $check.journal; $ownerRecord = $journal.record
      try {
        if ($journal.manifest.jobId -cne $ownerRecord.job.id -or (Get-CrewProjectPathKey $journal.manifest.repo) -cne $repoKey -or
            (Get-CrewReviewRepository $ownerRecord.job)) { throw [IO.InvalidDataException]::new() }
        $journal.manifest.repo = $ownerRecord.job.gitTop
        $view.conflicts = @(Restore-CrewReviewJournal $journal -Interrupted)
        if ($view.conflicts.Count) { return @{ status = 409; view = $view } }
        Save-CrewReviewAction $ownerRecord $Action -Hash $Hash
        Close-CrewReviewJournal $ownerRecord.folder
        $count = $journal.manifest.files.Count; $eventId = $ownerRecord.job.id
      } catch {
        $view.blockers += @{ code = 'does-not-fit'; message = 'The saved recovery could not be verified or completed. Keep the journal.' }
        return @{ status = 409; view = $view }
      }
    } elseif (($Action -ceq 'apply' -and $view.state -eq 'ready') -or ($Action -ceq 'undo' -and $view.canUndo)) {
      $completed = if ($Action -ceq 'apply') { Invoke-CrewReviewTransaction $record $check } else { Invoke-CrewReviewUndo $record $check }
      if (-not $completed) { return @{ status = 409; view = $view } }
      $count = $check.paths.Count; $eventId = $JobId
    } else {
      if (-not $view.blockers.Count) { Set-CrewReviewBlock $view 'does-not-fit' -Message 'That action is no longer available. Refresh and review the current state.' }
      return @{ status = 409; view = $view }
    }
    Write-CrewEvent -JobId $eventId -Type 'job.applied' -Fields @{ action = $Action; files = $count }
    if ($record.job.id -ceq $eventId -and $Action -eq 'recover') { $record = $ownerRecord }
    return @{ status = 200; view = (Get-CrewReviewCheck $record).view }
  } catch [TimeoutException] {
    $view = @{ state = 'blocked'; patchHash = $null; repo = $initial.job.gitTop; branch = $null; sourceBranch = $initial.job.sourceBranch;
      files = @(); blockers = @(); warnings = @(); canUndo = $false }
    Set-CrewReviewBlock $view 'busy' -Message 'Another task or patch operation is busy. Wait and check again.'
    return @{ status = 409; view = $view }
  } finally {
    if ($registryLock) { Exit-CrewLock $registryLock }
    if ($repoLock) { Exit-CrewLock $repoLock }
  }
}
