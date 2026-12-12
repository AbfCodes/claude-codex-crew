#Requires -Version 7.5
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Use bash tests/run.sh on Linux or macOS.' }
$timer = [Diagnostics.Stopwatch]::StartNew()

$repo = Split-Path $PSScriptRoot
$temp = [IO.Directory]::CreateTempSubdirectory('crewtest.')
$bin = Join-Path $temp.FullName 'bin'
$pkg = Join-Path $temp.FullName 'pkg'
$testHome = Join-Path $temp.FullName 'home'
$saved = @{}
try {
  $files = @(git -C $repo -c core.quotePath=false ls-files -co --exclude-standard)
  if ($LASTEXITCODE -ne 0) { throw 'Could not list repository files.' }
  foreach ($file in $files | Sort-Object -Unique) {
    $source = Join-Path $repo $file
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
    $dest = Join-Path $pkg $file
    $null = [IO.Directory]::CreateDirectory((Split-Path $dest))
    Copy-Item -LiteralPath $source -Destination $dest
  }
  $entry = Join-Path $bin 'node_modules/@openai/codex/bin/codex.js'
  $null = [IO.Directory]::CreateDirectory((Split-Path $entry))
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'codex-stub.js') -Destination $entry
  '@node "%~dp0node_modules\@openai\codex\bin\codex.js" %*' | Set-Content -LiteralPath (Join-Path $bin 'codex.cmd') -Encoding ascii

  foreach ($key in 'HOME', 'CLAUDE_CONFIG_DIR', 'CODEX_HOME', 'PATH', 'GIT_CONFIG_GLOBAL', 'OLLAMA_HOST') {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key)
  }
  $null = [IO.Directory]::CreateDirectory($testHome)
  $env:HOME = $testHome
  $env:CLAUDE_CONFIG_DIR = Join-Path $testHome '.claude'
  $env:CODEX_HOME = Join-Path $testHome '.codex'
  $env:PATH = "$bin;$PSHOME;$env:PATH"
  $env:GIT_CONFIG_GLOBAL = Join-Path $testHome '.gitconfig'
  Remove-Item Env:OLLAMA_HOST -ErrorAction SilentlyContinue
  git config --global user.name test
  if ($LASTEXITCODE -ne 0) { throw 'Could not set test git name.' }
  git config --global user.email test@example.invalid
  if ($LASTEXITCODE -ne 0) { throw 'Could not set test git email.' }

  Push-Location -LiteralPath $temp.FullName
  try {
    pwsh -NoProfile -File (Join-Path $pkg 'tests/tests.ps1') -Pkg $pkg
    $suiteExit = $LASTEXITCODE
  } finally { Pop-Location }
} finally {
  foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
  $dispatcher = Join-Path $testHome '.claude/codex-crew/codex-dispatch.ps1'
  try {
    Get-Process -Name pwsh -ErrorAction SilentlyContinue | Where-Object {
      $_.CommandLine -and $_.CommandLine.Contains($dispatcher, [StringComparison]::OrdinalIgnoreCase)
    } | ForEach-Object { $_.Kill($true); $_.WaitForExit() }
  } finally {
    $target = (Resolve-Path -LiteralPath $temp.FullName).ProviderPath
    if ($target -ne $temp.FullName -or (Split-Path $target) -ne [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())) {
      throw "Unexpected test directory: $target"
    }
    Remove-Item -LiteralPath $target -Recurse -Force
  }
}
Write-Output ('Total suite duration: {0:F1} seconds' -f $timer.Elapsed.TotalSeconds)
exit $suiteExit
