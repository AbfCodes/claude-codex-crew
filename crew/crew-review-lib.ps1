$script:CrewReviewIdPattern = '[0-9]{4}-[0-9]{6}-[0-9a-f]{4}'
$script:CrewReviewTokens = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)

function Get-CrewReviewTime([int]$Maximum = 20000) {
  if (-not $reviewDeadline) { return $Maximum }
  $left = $reviewDeadline - [Environment]::TickCount64
  if ($left -le 0) { throw [TimeoutException]::new('The review exceeded 20 seconds. Nothing further will be written.') }
  return [int][Math]::Min($Maximum, $left)
}

# Creating branches stays off until it is switched on in crew.json (controlRoom.applyPatches).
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
  if ([string]::Equals($job.id, $JobId, [StringComparison]::Ordinal)) { @{ job = $job; path = $item.FullName; folder = $folder } }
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

function Invoke-CrewReviewGit([string]$Folder, [string[]]$Arguments, [byte[]]$Patch, [string]$IndexPath, [switch]$PrivateWorktree) {
  $null = Get-CrewReviewTime
  $configArgs = @('config', '--null', '--name-only', '--get-regexp', '^filter\.')
  $config = Invoke-CrewReviewGitProcess -Folder $Folder -Arguments $configArgs -IndexPath $IndexPath -PrivateWorktree:$PrivateWorktree
  if ($config.code -notin 0, 1) { throw [IO.IOException]::new() }
  $options = @(foreach ($key in $config.text.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
    if ($key -cnotmatch '^filter\.([^\x00-\x1f]+)\.[^.]+$') { throw [IO.InvalidDataException]::new('An unsupported Git filter is configured.') }
    foreach ($setting in 'process', 'clean', 'smudge') { '-c'; "filter.$($Matches[1]).$setting=" }; '-c'; "filter.$($Matches[1]).required=false"
  })
  # Configured drivers (Git LFS is installed globally by Git for Windows) are disabled above for every call; files that use a filter are refused by the attribute check.
  Invoke-CrewReviewGitProcess -Folder $Folder -Arguments ($options + $Arguments) -Patch $Patch -IndexPath $IndexPath -PrivateWorktree:$PrivateWorktree
}

function Invoke-CrewReviewGitProcess([string]$Folder, [string[]]$Arguments, [byte[]]$Patch, [string]$IndexPath, [switch]$PrivateWorktree) {
  $start = [Diagnostics.ProcessStartInfo]::new((Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source)
  $start.WorkingDirectory = $Folder; $start.UseShellExecute = $false; $start.CreateNoWindow = $true
  $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true; $start.RedirectStandardInput = $true
  $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
  $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false, $true)
  foreach ($key in @($start.Environment.Keys)) { if ($key -like 'GIT_*' -and $key -notin 'GIT_CONFIG_SYSTEM', 'GIT_CONFIG_GLOBAL') { $null = $start.Environment.Remove($key) } }
  $start.Environment['GIT_TERMINAL_PROMPT'] = '0'; $start.Environment['GIT_OPTIONAL_LOCKS'] = '0'
  $start.Environment['GIT_LITERAL_PATHSPECS'] = '1'; $start.Environment['GIT_NO_LAZY_FETCH'] = '1'
  $start.Environment['GIT_NO_REPLACE_OBJECTS'] = '1'
  if ($PrivateWorktree) {
    $start.Environment['GIT_DIR'] = Join-Path $Folder '.git'
    $start.Environment['GIT_WORK_TREE'] = $Folder
  }
  if ($IndexPath) { $start.Environment['GIT_INDEX_FILE'] = $IndexPath }
  $emptyAttributes = [IO.Path]::GetTempFileName(); $process = $null
  try {
    foreach ($argument in @('-c', "core.hooksPath=$(if ($IsWindows) { 'NUL' } else { '/dev/null' })", '-c', 'core.fsmonitor=false',
        '-c', 'submodule.recurse=false', '-c', 'core.sparseCheckout=false', '-c', 'core.splitIndex=false', '-c', 'apply.ignoreWhitespace=false', '-c', 'maintenance.auto=false', '-c', 'gc.auto=0',
        '-c', 'core.protectNTFS=true', '-c', 'core.protectHFS=true', '-c', "core.attributesFile=$emptyAttributes") + $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    try {
      if ($Patch) {
        $write = $process.StandardInput.BaseStream.WriteAsync($Patch, 0, $Patch.Length)
        if (-not $write.Wait((Get-CrewReviewTime 5000))) { throw [TimeoutException]::new() }
      }
    } catch [AggregateException] { if (-not $process.HasExited) { throw } }
    $process.StandardInput.Close()
    if (-not $process.WaitForExit((Get-CrewReviewTime 5000)) -or -not $stdout.Wait((Get-CrewReviewTime 1000)) -or -not $stderr.Wait((Get-CrewReviewTime 1000))) { throw [TimeoutException]::new() }
    return @{ code = $process.ExitCode; text = $stdout.Result }
  } finally {
    try { if ($process -and -not $process.HasExited) { $process.Kill($true); $null = $process.WaitForExit(1000) } }
    finally { if ($process) { $process.Dispose() }; [IO.File]::Delete($emptyAttributes) }
  }
}

function Get-CrewReviewHash([byte[]]$Bytes) {
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Test-CrewReviewPath([string]$Path) {
  if (-not $Path -or $Path -match '[\\:"<>|?*\x00-\x1f\x7f]' -or [IO.Path]::IsPathRooted($Path)) { return $false }
  foreach ($part in $Path.Split('/')) {
    if (-not $part -or $part -in '.', '..', '.git' -or $part -match '[. ]$|~[0-9]|^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3]) *(?:\.|$)') { return $false }
  }
  return $true
}

function ConvertFrom-CrewQuotedPath([string]$Name) {
  if (-not $Name.StartsWith('"')) { return $Name }
  if ($Name -cnotmatch '^"((?:[^"\\]|\\[0-3][0-7]{2})*)"$') { throw [ArgumentException]::new() }
  $bytes = [Collections.Generic.List[byte]]::new()
  foreach ($part in [regex]::Matches($Matches[1], '[^\\]+|\\([0-3][0-7]{2})')) {
    if ($part.Groups[1].Success) { $bytes.Add([Convert]::ToByte($part.Groups[1].Value, 8)) }
    else { $bytes.AddRange([Text.Encoding]::UTF8.GetBytes($part.Value)) }
  }
  return [Text.UTF8Encoding]::new($false, $true).GetString($bytes.ToArray())
}

function Read-CrewReviewPatch([byte[]]$Bytes) {
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
  if ($text.Contains([char]0) -or -not $text.EndsWith([char]10)) { throw [ArgumentException]::new() }
  $files = [Collections.Generic.List[object]]::new(); $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $file = $null; $oldLeft = $newLeft = 0; $secret = $false
  foreach ($raw in $text.Substring(0, $text.Length - 1).Split([char]10)) {
    $null = Get-CrewReviewTime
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
    if ($line -cmatch '^diff --git ("a/[^"\r\n]+"|a/[^"\r\n]+) ("b/[^"\r\n]+"|b/[^"\r\n]+)$' -and $line.Contains('"')) {
      $oldName = ConvertFrom-CrewQuotedPath $Matches[1]; $newName = ConvertFrom-CrewQuotedPath $Matches[2]
      $line = "diff --git $oldName $newName"
    } elseif ($line -cmatch '^(--- |\+\+\+ |(?:copy|rename) (?:from|to) )(".+")\t?$') {
      $line = $Matches[1] + (ConvertFrom-CrewQuotedPath $Matches[2])
    }
    if ($line -cmatch '^diff --git a/(.+) b/(.+)$' -and [regex]::Matches($line, ' b/').Count -eq 1) {
      $oldPath = $Matches[1]; $newPath = $Matches[2]
      if (-not (Test-CrewReviewPath $oldPath) -or -not (Test-CrewReviewPath $newPath) -or
          -not $paths.Add($oldPath) -or ($oldPath -cne $newPath -and -not $paths.Add($newPath))) { throw [ArgumentException]::new() }
      $file = @{ old = $oldPath; path = $newPath; added = 0; removed = 0; oldHeader = $false; newHeader = $false; hunks = $false; movedFrom = ''; movedTo = '' }
      $files.Add($file)
      if ($paths.Count -gt 300) { throw [IO.InvalidDataException]::new('The patch affects more than 300 files.') }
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
  $null = Get-CrewReviewTime
  try { return [IO.File]::GetAttributes($Path) }
  catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return }
}

function Get-CrewReviewMetadataPath([string]$Path, [string]$Prefix) {
  $flags = Get-CrewReviewEntry $Path
  if ($null -eq $flags -or ($flags -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory))) { throw [IO.IOException]::new() }
  $reader = [IO.BinaryReader]::new([IO.File]::Open($Path, 'Open', 'Read', 'Read'))
  try { $bytes = $reader.ReadBytes(4097) } finally { $reader.Dispose() }
  if ($bytes.Length -gt 4096) { throw [IO.IOException]::new() }
  $value = [Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimEnd([char]13, [char]10)
  if (-not $value.StartsWith($Prefix, [StringComparison]::Ordinal)) { throw [IO.IOException]::new() }
  $value = $value.Substring($Prefix.Length)
  if (-not $value -or $value -match '[\x00-\x1f]') { throw [IO.IOException]::new() }
  $directory = [IO.Path]::GetFullPath($value, [IO.Path]::GetDirectoryName($Path))
  if (-not (Test-CrewLocalProjectPath $directory) -or (Get-CrewLocalProjectState $directory)) { throw [IO.IOException]::new() }
  return $directory
}

function Get-CrewReviewRunFolder([string]$Folder) {
  if (-not (Test-CrewLocalProjectPath $Folder)) { throw [IO.IOException]::new() }
  $parents = [Collections.Generic.Stack[string]]::new()
  for ($directory = [IO.DirectoryInfo]::new($Folder); $directory.Parent; $directory = $directory.Parent) { $parents.Push($directory.Name) }
  $resolved = $directory.FullName
  foreach ($name in $parents) {
    $item = [IO.DirectoryInfo]::new((Join-Path $resolved $name))
    if (-not $item.Exists) { throw [IO.IOException]::new() }
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { $item = $item.ResolveLinkTarget($true) }
    if (-not $item -or -not (Test-CrewLocalProjectPath $item.FullName)) { throw [IO.IOException]::new() }
    $resolved = $item.FullName
  }
  if (Get-CrewLocalProjectState $resolved) { throw [IO.IOException]::new() }
  return $resolved
}

function Get-CrewReviewRepository($Job) {
  try {
    if (-not (Test-CrewLocalProjectPath $Job.gitTop -SyntaxOnly)) { return 'repo-changed' }
    $registry = [IO.File]::ReadAllText((Join-Path $script:CrewDir 'projects.json')) | ConvertFrom-Json -AsHashtable -DateKind String
    if (-not (Test-CrewRegisteredProject $Job $registry)) { return 'repo-changed' }
  } catch { return 'repo-changed' }
  $problem = Get-CrewLocalProjectState $Job.gitTop
  if ($problem) { return $problem }
  $gitDirectory = Join-Path $Job.gitTop '.git'; $metadata = Get-CrewReviewEntry $gitDirectory
  if ($null -eq $metadata -or ($metadata -band [IO.FileAttributes]::ReparsePoint)) { return 'repo-changed' }
  try {
    if (-not ($metadata -band [IO.FileAttributes]::Directory)) { $gitDirectory = Get-CrewReviewMetadataPath $gitDirectory 'gitdir: ' }
    $commonFile = Join-Path $gitDirectory 'commondir'
    if ($null -ne (Get-CrewReviewEntry $commonFile)) { $null = Get-CrewReviewMetadataPath $commonFile '' }
  } catch { return 'repo-changed' }
  $probe = Invoke-CrewReviewGit $Job.gitTop @('rev-parse', '--show-toplevel')
  if ($probe.code -or (Get-CrewProjectPathKey $probe.text.TrimEnd([char]13, [char]10)) -cne (Get-CrewProjectPathKey $Job.gitTop) -or
      $Job.baseCommit -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { return 'repo-changed' }
  if ($Job.projectKey) {
    $origin = Invoke-CrewReviewGit $Job.gitTop @('config', '--get-all', 'remote.origin.url')
    $remotes = @($origin.text.TrimEnd([char]13, [char]10) -split '\r?\n')
    if ($origin.code -notin 0, 1 -or $remotes.Count -ne 1 -or
        (Get-CrewProjectKey -Path $Job.gitTop -Remote (ConvertTo-CrewRemote $remotes[0])) -cne $Job.projectKey) { return 'repo-changed' }
  }
  $baseType = Invoke-CrewReviewGit $Job.gitTop @('cat-file', '-t', $Job.baseCommit)
  if ($baseType.code -or $baseType.text.Trim() -cne 'commit') { return 'base-missing' }
}

function Set-CrewReviewBlock($View, [string]$Code, [string]$Message) {
  $View.state = 'blocked'; $View.canDelete = $false
  $View.blockers += @{ code = $Code; message = $Message }
}

function Get-CrewReviewBranch($Job) {
  if ($Job.id -cnotmatch "\A$script:CrewReviewIdPattern\z") { throw [IO.InvalidDataException]::new('Invalid task ID.') }
  $slug = (([string]$Job.name).ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
  if ($slug.Length -gt 60) { $slug = $slug.Substring(0, 60).TrimEnd('-') }
  if (-not $slug) { $slug = 'task' }
  "crew/$slug-$($Job.id.Substring($Job.id.Length - 4))"
}

function Test-CrewReviewBranchInUse([string]$Repo, [string]$Ref) {
  $trees = Invoke-CrewReviewGit $Repo @('worktree', 'list', '--porcelain', '-z')
  if ($trees.code) { throw [IO.IOException]::new() }
  return "branch $Ref" -cin $trees.text.Split([char]0)
}

function Get-CrewReviewCommonKey([string]$Repo) {
  $common = Invoke-CrewReviewGit $Repo @('rev-parse', '--path-format=absolute', '--git-common-dir')
  $directory = $common.text.TrimEnd([char]13, [char]10)
  if ($common.code -or -not (Test-CrewLocalProjectPath $directory) -or (Get-CrewLocalProjectState $directory)) { throw [IO.InvalidDataException]::new('The repository metadata location cannot be verified.') }
  Get-CrewProjectPathKey $directory
}

function Assert-CrewReviewBase($Record, $Check) {
  $repo = $Record.job.gitTop; $base = $Record.job.baseCommit
  $tree = Invoke-CrewReviewGit $repo @('ls-tree', '-r', '-l', '-z', $base)
  if ($tree.code) { throw [IO.IOException]::new() }
  $size = 2L * $Check.bytes.Length
  $paths = [Collections.Generic.HashSet[string]]::new([string[]]$Check.paths, [StringComparer]::Ordinal)
  foreach ($entry in $tree.text.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
    $null = Get-CrewReviewTime
    if ($entry -cnotmatch '^100(?:644|755) blob [0-9a-f]+ +([0-9]+)\t(.+)$' -or -not (Test-CrewReviewPath $Matches[2])) {
      throw [IO.InvalidDataException]::new('The base contains an unsafe path, symlink or submodule. Create the branch yourself.')
    }
    $size += 2L * [long]$Matches[1]
    $null = $paths.Add($Matches[2])
    if ($paths.Count -gt 10000) { throw [IO.InvalidDataException]::new('The base checkout would exceed 10,000 paths.') }
    if ($size -gt 64MB) { throw [IO.InvalidDataException]::new('Base and patch content exceed the 64 MiB review budget.') }
  }
  $indexPath = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::Delete($indexPath)
    if ((Invoke-CrewReviewGit $repo @('read-tree', $base) -IndexPath $indexPath).code) { throw [IO.IOException]::new() }
    $pathBytes = [Text.Encoding]::UTF8.GetBytes((@($paths) -join [char]0) + [char]0)
    $attrs = Invoke-CrewReviewGit $repo @('check-attr', '--cached', '-z', '--stdin', 'filter', 'working-tree-encoding') -IndexPath $indexPath -Patch $pathBytes
    $parts = $attrs.text.Split([char]0)
    if ($attrs.code -or $parts.Count -ne ($paths.Count * 6 + 1)) { throw [IO.IOException]::new() }
    for ($offset = 2; $offset -lt $parts.Count; $offset += 3) {
      if ($parts[$offset - 1] -ceq 'filter' -and $parts[$offset] -cne 'unspecified') { throw [IO.InvalidDataException]::new('A patch file has a Git filter attribute. Create the branch yourself.') }
      if ($parts[$offset] -cnotin 'unspecified', 'unset') { throw [IO.IOException]::new() }
    }
    $fit = Invoke-CrewReviewGit $repo @('apply', '--cached', '--check', '--whitespace=nowarn', '-') -Patch $Check.bytes -IndexPath $indexPath
    if ($fit.code) { throw [IO.InvalidDataException]::new('The patch does not apply cleanly to the base commit.') }
  } finally { [IO.File]::Delete($indexPath); [IO.File]::Delete("$indexPath.lock") }
}

function Get-CrewReviewExpectedTree($Record, $Check) {
  $repo = $Record.job.gitTop; $indexPath = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::Delete($indexPath)
    if ((Invoke-CrewReviewGit $repo @('read-tree', $Check.view.baseCommit) -IndexPath $indexPath).code -or
        (Invoke-CrewReviewGit $repo @('apply', '--cached', '--whitespace=nowarn', '-') -Patch $Check.bytes -IndexPath $indexPath).code) { throw [IO.IOException]::new() }
    $tree = Invoke-CrewReviewGit $repo @('write-tree') -IndexPath $indexPath
    if ($tree.code -or $tree.text.Trim() -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw [IO.IOException]::new() }
    return $tree.text.Trim()
  } finally { [IO.File]::Delete($indexPath); [IO.File]::Delete("$indexPath.lock") }
}

function Get-CrewReviewCheck($Record, [switch]$Recheck, [string]$PreviewHash) {
  if (-not $reviewDeadline) { $reviewDeadline = [Environment]::TickCount64 + 20000 }
  $job = $Record.job; $repo = $job.gitTop
  $view = @{ state = 'blocked'; patchHash = $null; repo = $repo; branch = $null; baseCommit = $job.baseCommit; sourceBranch = $job.sourceBranch;
    files = @(); blockers = @(); warnings = @(); canDelete = $false }
  $check = @{ view = $view }
  try {
    foreach ($name in 'apply-journal', 'apply-undo') {
      $saved = Join-Path $Record.folder $name
      if ($null -ne (Get-CrewReviewEntry $saved)) { $view.warnings += @{ code = 'saved-files'; message = "An earlier version left saved files in $saved; nothing will be done with them." } }
    }
    if ($view.warnings.Count) { Set-CrewReviewBlock $view 'saved-files' -Message 'The run contains saved files from an earlier version.'; return $check }
    if ($job.status -ne 'done') { Set-CrewReviewBlock $view 'not-finished' -Message 'Wait for the task to finish successfully.'; return $check }
    if ($job.mode -ne 'write') { Set-CrewReviewBlock $view 'not-a-patch' -Message 'Only finished write tasks have a patch.'; return $check }
    $view.branch = Get-CrewReviewBranch $job; $check.ref = "refs/heads/$($view.branch)"
    $check.folder = Get-CrewReviewRunFolder $Record.folder
    $problem = Get-CrewReviewRepository $job
    if ($problem) {
      Set-CrewReviewBlock $view $problem -Message $(if ($problem -eq 'base-missing') { 'The recorded base commit is missing from the repository.' } else { 'Open the original repository at the recorded folder, with its original history and origin.' })
      return $check
    }
    $check.repoKey = Get-CrewReviewCommonKey $repo
    if ($job.name -match '[\x00-\x1f\x7f]') { throw [IO.InvalidDataException]::new('The task name cannot be used safely as a commit message.') }
    $current = Invoke-CrewReviewGit $repo @('symbolic-ref', '--quiet', '--short', 'HEAD')
    if ($current.code -notin 0, 1) { throw [IO.IOException]::new() }
    $view.currentBranch = if ($current.code -eq 0) { $current.text.TrimEnd([char]13, [char]10) } else { 'HEAD' }
    $patchPath = Join-Path $check.folder 'changes.patch'; $flags = Get-CrewReviewEntry $patchPath
    if ($null -eq $flags -or ($flags -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory))) {
      Set-CrewReviewBlock $view 'not-a-patch' -Message 'There is no regular patch file for this task.'; return $check
    }
    $reader = [IO.BinaryReader]::new([IO.File]::Open($patchPath, 'Open', 'Read', 'Read'))
    try { $check.bytes = $reader.ReadBytes(5MB + 1) } finally { $reader.Dispose() }
    if (-not $check.bytes.Length) { Set-CrewReviewBlock $view 'not-a-patch' -Message 'The patch is empty.'; return $check }
    if ($check.bytes.Length -gt 5MB) { Set-CrewReviewBlock $view 'too-large' -Message 'Too large to review here; apply it yourself after reading it'; return $check }
    $view.patchHash = Get-CrewReviewHash $check.bytes
    $raw = [Text.UTF8Encoding]::new($false, $true).GetString($check.bytes)
    if ($raw.Length -gt 200000) { Set-CrewReviewBlock $view 'too-large' -Message 'Too large to review here; apply it yourself after reading it'; return $check }
    if (@($job.blockedSecrets | Where-Object { $null -ne $_ }).Count) { Set-CrewReviewBlock $view 'secret' -Message 'The patch may contain a secret. Remove it and generate a new patch.'; return $check }
    $patch = Read-CrewReviewPatch $check.bytes
    if ($patch.secret) { Set-CrewReviewBlock $view 'secret' -Message 'The patch may contain a secret. Remove it and generate a new patch.'; return $check }
    if ((Protect-CrewControlRoomText $raw) -cne $raw) { Set-CrewReviewBlock $view 'redacted' -Message 'This patch contains text that is hidden for safety; review and apply it yourself.'; return $check }
    if (-not (Test-CrewReviewPatchInventory $repo $patch -Bytes $check.bytes) -or ($patch.paths -match '(?:^|/)\.gitattributes$')) { throw [IO.IOException]::new() }
    $check.paths = $patch.paths
    $view.files = @($patch.files | ForEach-Object { @{ path = $_.path; oldPath = $_.old; added = $_.added; removed = $_.removed } })
    $symbolic = Invoke-CrewReviewGit $repo @('symbolic-ref', '--quiet', $check.ref)
    if ($symbolic.code -eq 0) { Set-CrewReviewBlock $view 'branch-exists' -Message 'The proposed branch is a symbolic ref.'; return $check }
    if ($symbolic.code -notin 1, 128) { throw [IO.IOException]::new() }
    $existing = Invoke-CrewReviewGit $repo @('show-ref', '--verify', '--hash', $check.ref)
    if ($existing.code -notin 0, 128) { throw [IO.IOException]::new() }
    if ($existing.code -eq 0) {
      $commit = $existing.text.TrimEnd([char]13, [char]10)
      if ($job.branched.branch -cne $view.branch -or $job.branched.commit -cne $commit -or $job.branched.patchHash -cne $view.patchHash) {
        Set-CrewReviewBlock $view 'branch-exists' -Message 'The proposed branch is already taken or has moved.'; return $check
      }
      $view.state = 'branched'; $view.commit = $commit
      $view.canDelete = -not (Test-CrewReviewBranchInUse $repo $check.ref)
      if (-not $view.canDelete) { $view.warnings += @{ code = 'branch-in-use'; message = 'The branch is checked out in a worktree.' } }
    } else {
      $refs = Invoke-CrewReviewGit $repo @('for-each-ref', '--format=%(refname)', 'refs/heads/crew')
      if ($refs.code) { throw [IO.IOException]::new() }
      foreach ($ref in ($refs.text.Trim() -split '\r?\n')) {
        if ($ref -eq 'refs/heads/crew' -or $ref -eq $check.ref -or $ref.StartsWith($check.ref + '/', [StringComparison]::OrdinalIgnoreCase)) {
          Set-CrewReviewBlock $view 'branch-exists' -Message 'The proposed branch name conflicts with an existing ref.'; return $check
        }
      }
      Assert-CrewReviewBase $Record $check
      $runKey = Get-CrewProjectPathKey $check.folder; $repoKey = Get-CrewProjectPathKey $repo
      if ($runKey -ceq $repoKey -or $runKey.StartsWith($repoKey.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)) {
        throw [IO.InvalidDataException]::new('The private worktree cannot be created safely outside the working folder.')
      }
      if ($null -ne (Get-CrewReviewEntry (Join-Path $check.folder 'branch-wt'))) { throw [IO.InvalidDataException]::new('The private worktree folder already exists. Inspect it before continuing.') }
      $view.state = 'ready'
    }
    foreach ($warning in @(
      @('out-of-scope', [bool]$job.outOfScope, 'Some files were outside the task scope. Review the file list carefully.'),
      @('encoding', [bool]$job.encodingBroken, 'The task reported an encoding problem. Check the affected files.'),
      @('large-deletes', [bool]$job.largeDeletes, 'The task reported large deletions. Check that they are intended.'),
      @('not-reviewed', -not $job.verdict.result, 'No verdict was recorded. Review the patch before creating a branch.'),
      @('other-branch', ($job.sourceBranch -and $job.sourceBranch -cne $view.currentBranch), 'The current branch differs from the source branch.'),
      @('rejected', ($job.verdict.result -eq 'rejected'), 'This task was sent back. Make sure you still want its changes.'))) {
      if ($warning[1]) { $view.warnings += @{ code = $warning[0]; message = $warning[2] } }
    }
    if (-not $Recheck -and $PreviewHash -cne $view.patchHash) { Set-CrewReviewBlock $view 'preview-changed' -Message 'The patch changed since you looked at it'; return $check }
    if ($view.state -eq 'ready') { Set-CrewReviewConfirmation $Record $check -Action branch -Recheck:$Recheck }
    elseif ($view.canDelete) { Set-CrewReviewConfirmation $Record $check -Action delete-branch -Recheck:$Recheck }
  } catch [IO.InvalidDataException], [TimeoutException] { Set-CrewReviewBlock $view 'does-not-fit' -Message $_.Exception.Message }
  catch { Set-CrewReviewBlock $view 'does-not-fit' -Message 'The patch or base could not be verified safely. Inspect them before continuing.' }
  return $check
}

function Set-CrewReviewConfirmation($Record, $Check, [string]$Action, [switch]$Recheck) {
  $view = $Check.view; $key = $Check.repoKey
  $binding = @($Action, $key, $Check.folder, $Record.job.gitTop, $Record.job.id, $Record.job.projectKey, $Record.job.name, $view.patchHash, $view.baseCommit, $view.branch, $Record.job.branched) | ConvertTo-Json -Depth 20 -Compress
  $Check.binding = Get-CrewReviewHash ([Text.Encoding]::UTF8.GetBytes($binding))
  if ($Recheck) { return }
  $now = [Environment]::TickCount64
  foreach ($token in @($script:CrewReviewTokens.psbase.Keys)) { if ($script:CrewReviewTokens[$token].expires -le $now) { $null = $script:CrewReviewTokens.Remove($token) } }
  $view.confirmation = [Convert]::ToHexStringLower([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
  $script:CrewReviewTokens[$view.confirmation] = @{ action = $Action; repo = $key; binding = $Check.binding; expires = $now + 300000 }
}

function New-CrewReviewBranch {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'reviewDeadline', Justification = 'Cleanup has its own bounded deadline.')]
  param($Record, $Check)
  $repo = $Record.job.gitTop; $view = $Check.view; $folder = Join-Path $Check.folder 'branch-wt'
  $commit = $null; $attempted = $false
  try {
    if ($null -ne (Get-CrewReviewEntry $folder)) { throw [IO.IOException]::new() }
    $expectedTree = Get-CrewReviewExpectedTree $Record $Check
    $trees = Invoke-CrewReviewGit $repo @('worktree', 'list', '--porcelain', '-z')
    if ($trees.code) { throw [IO.IOException]::new() }
    $folderKey = Get-CrewProjectPathKey $folder
    foreach ($line in $trees.text.Split([char]0)) {
      if (-not $line.StartsWith('worktree ', [StringComparison]::Ordinal)) { continue }
      $treeKey = Get-CrewProjectPathKey $line.Substring(9)
      if ($treeKey -ceq $folderKey) {
        if ((Invoke-CrewReviewGit $repo @('worktree', 'remove', '--force', $folder)).code) { throw [IO.IOException]::new() }
      } elseif ($folderKey.StartsWith($treeKey.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)) {
        throw [IO.InvalidDataException]::new('The private worktree would be inside an existing working folder.')
      }
    }
    if ((Invoke-CrewReviewGit $repo @('worktree', 'prune', '--expire=never')).code) { throw [IO.IOException]::new() }
    $attempted = $true
    if ((Invoke-CrewReviewGit $repo @('worktree', 'add', '--detach', '--no-checkout', $folder, $view.baseCommit)).code) { throw [IO.IOException]::new() }
    $privateGit = Get-CrewReviewMetadataPath (Join-Path $folder '.git') 'gitdir: '
    $privateCommon = Get-CrewReviewMetadataPath (Join-Path $privateGit 'commondir') ''
    if ((Get-CrewProjectPathKey $privateCommon) -cne $Check.repoKey -or (Get-CrewProjectPathKey ([IO.Path]::GetDirectoryName($privateGit))) -cne (Get-CrewProjectPathKey (Join-Path $privateCommon 'worktrees'))) { throw [IO.IOException]::new() }
    $top = Invoke-CrewReviewGit $folder @('rev-parse', '--show-toplevel') -PrivateWorktree
    if ($top.code -or (Get-CrewProjectPathKey $top.text.Trim()) -cne (Get-CrewProjectPathKey $folder)) { throw [IO.IOException]::new() }
    if ((Invoke-CrewReviewGit $folder @('read-tree', '--reset', '-u', $view.baseCommit) -PrivateWorktree).code) { throw [IO.IOException]::new() }
    if ((Invoke-CrewReviewGit $folder @('apply', '--index', '--whitespace=nowarn', '-') -Patch $Check.bytes -PrivateWorktree).code) { throw [IO.IOException]::new() }
    $signing = Invoke-CrewReviewGit $folder @('config', '--bool', '--get', 'commit.gpgsign') -PrivateWorktree
    if ($signing.code -notin 0, 1) { throw [IO.IOException]::new() }
    try { $result = Invoke-CrewReviewGit $folder @('commit', '--no-signoff', '--cleanup=verbatim', '-m', "$($Record.job.name) (crew $($Record.job.id))") -PrivateWorktree }
    catch [TimeoutException] {
      if ($signing.text.Trim() -ceq 'true') { throw [IO.InvalidDataException]::new('Git could not sign the commit; create the branch yourself') }
      throw
    }
    if ($result.code) {
      if ($signing.text.Trim() -ceq 'true') { throw [IO.InvalidDataException]::new('Git could not sign the commit; create the branch yourself') }
      throw [IO.InvalidDataException]::new('Git could not commit the patch. Check your Git identity and create the branch yourself.')
    }
    $result = Invoke-CrewReviewGit $folder @('rev-parse', '--verify', 'HEAD') -PrivateWorktree
    $commit = $result.text.Trim()
    if ($result.code -or $commit -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw [IO.IOException]::new() }
    $verified = Invoke-CrewReviewGit $folder @('show', '-s', '--no-show-signature', '--format=%P%n%T', $commit) -PrivateWorktree
    if ($verified.code -or ($verified.text.Trim() -replace '\r\n', "`n") -cne "$($view.baseCommit)`n$expectedTree") { throw [IO.InvalidDataException]::new('The committed tree differs from the reviewed patch. Create the branch yourself.') }
  } finally {
    if ($attempted) {
      & {
        $reviewDeadline = [Environment]::TickCount64 + 10000
        try { $removed = Invoke-CrewReviewGit $repo @('worktree', 'remove', '--force', $folder) }
        finally { $pruned = Invoke-CrewReviewGit $repo @('worktree', 'prune', '--expire=never') }
        if ($pruned.code -or $null -ne (Get-CrewReviewEntry $folder)) { throw [IO.InvalidDataException]::new('The private worktree could not be removed. Inspect the run folder before continuing.') }
        if ($removed.code) {
          $remaining = Invoke-CrewReviewGit $repo @('worktree', 'list', '--porcelain', '-z')
          if ($remaining.code -or "worktree $($folder.Replace('\', '/'))" -cin $remaining.text.Split([char]0)) { throw [IO.InvalidDataException]::new('The private worktree registration could not be removed.') }
        }
      }
    }
  }
  $result = Invoke-CrewReviewGit $repo @('update-ref', '--no-deref', $Check.ref, $commit, '')
  if ($result.code) { Set-CrewReviewBlock $view 'branch-exists' -Message 'The branch name is taken or unavailable.'; return $false }
  $Record.job.branched = @{ ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); branch = $view.branch; commit = $commit; patchHash = $view.patchHash }
  return $true
}

function Invoke-CrewReviewAction {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'reviewDeadline', Justification = 'Helpers read the action deadline through dynamic scope.')]
  param([string]$JobId, [string]$Action, [string]$Hash, [string]$Confirmation)
  $reviewDeadline = [Environment]::TickCount64 + 20000
  $initial = Get-CrewReviewRecord $JobId
  if (-not $initial) { throw [Collections.Generic.KeyNotFoundException]::new() }
  $ticket = if ($Confirmation) { $script:CrewReviewTokens[$Confirmation] }
  if ($Confirmation) { $null = $script:CrewReviewTokens.Remove($Confirmation) }
  $repoLock = $registryLock = $null
  $view = @{ state = 'blocked'; files = @(); blockers = @(); warnings = @(); repo = $initial.job.gitTop }
  try {
    if ($initial.job.status -ne 'done' -or $initial.job.mode -ne 'write') { return @{ status = 409; view = (Get-CrewReviewCheck $initial -Recheck).view } }
    $problem = Get-CrewReviewRepository $initial.job
    if ($problem) { Set-CrewReviewBlock $view $problem -Message 'The recorded repository or base could not be verified.'; return @{ status = 409; view = $view } }
    $repoKey = Get-CrewReviewCommonKey $initial.job.gitTop
    foreach ($token in @($script:CrewReviewTokens.psbase.Keys)) { if ($script:CrewReviewTokens[$token].repo -ceq $repoKey) { $null = $script:CrewReviewTokens.Remove($token) } }
    $lockKey = Get-CrewReviewHash ([Text.Encoding]::UTF8.GetBytes($repoKey))
    $repoLock = Enter-CrewLock -Name "apply-$lockKey" -TimeoutMs 100
    $registryLock = Enter-CrewLock -Name registry -TimeoutMs (Get-CrewReviewTime)
    $record = Get-CrewReviewRecord $JobId
    if (-not $record -or $record.job.gitTop -cne $initial.job.gitTop) { throw [IO.InvalidDataException]::new('The recorded repository changed. Check again before confirming.') }
    $check = Get-CrewReviewCheck $record -Recheck; $view = $check.view
    if ($view.state -eq 'blocked') { return @{ status = 409; view = $view } }
    if ($Hash -cne $view.patchHash -or $check.repoKey -cne $repoKey -or -not $ticket -or $ticket.repo -cne $repoKey -or $ticket.action -cne $Action -or $ticket.expires -le [Environment]::TickCount64 -or $ticket.binding -cne $check.binding) {
      Set-CrewReviewBlock $view 'preview-changed' -Message 'This confirmation is missing, expired, or no longer matches. Check again before confirming.'
      return @{ status = 409; view = $view }
    }
    if ($Action -ceq 'branch' -and $view.state -eq 'ready') {
      if (-not (New-CrewReviewBranch $record $check)) { return @{ status = 409; view = $view } }
    } elseif ($Action -ceq 'delete-branch' -and $view.state -eq 'branched' -and $view.canDelete) {
      if ((Test-CrewReviewBranchInUse $record.job.gitTop $check.ref) -or (Invoke-CrewReviewGit $record.job.gitTop @('update-ref', '--no-deref', '-d', $check.ref, $view.commit)).code) {
        Set-CrewReviewBlock $view 'branch-exists' -Message 'The branch moved or is in use. Nothing was deleted.'; return @{ status = 409; view = $view }
      }
      $record.job.branchDeleted = @{ ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); branch = $view.branch; commit = $view.commit; patchHash = $Hash }
      $null = $record.job.Remove('branched')
    } else { throw [IO.InvalidDataException]::new('That action is no longer available. Check again.') }
    Write-CrewFileAtomic -Path (Join-Path $check.folder 'job.json') -Text ($record.job | ConvertTo-Json -Depth 100)
    Write-CrewEvent -JobId $JobId -Type $(if ($Action -eq 'branch') { 'job.branched' } else { 'job.branch-deleted' }) -Fields @{ files = $check.paths.Count }
    if ($Action -ceq 'branch') {
      $view.state = 'branched'; $view.commit = $record.job.branched.commit; $view.canDelete = $true
      Set-CrewReviewConfirmation $record $check -Action delete-branch
    } else {
      $view.state = 'ready'; $view.canDelete = $false; $null = $view.Remove('commit')
      Set-CrewReviewConfirmation $record $check -Action branch
    }
    return @{ status = 200; view = $view }
  } catch [IO.InvalidDataException] { Set-CrewReviewBlock $view 'does-not-fit' -Message $_.Exception.Message }
  catch [TimeoutException] { Set-CrewReviewBlock $view 'busy' -Message 'The branch operation timed out or another operation is busy. Check again.' }
  catch { Set-CrewReviewBlock $view 'does-not-fit' -Message 'The branch operation could not be completed. Check again before retrying.' }
  finally {
    if ($registryLock) { Exit-CrewLock $registryLock }
    if ($repoLock) { Exit-CrewLock $repoLock }
  }
  return @{ status = 409; view = $view }
}
