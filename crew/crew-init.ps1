#Requires -Version 7.5
[CmdletBinding()]
param([string]$Path = '.', [switch]$Force)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'crew-lib.ps1')

if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
  Write-Output "CODEX-CREW: folder not found: $Path"
  exit 4
}
$gitTop = Get-CrewGitTop -Dir (Resolve-Path -LiteralPath $Path).Path
if (-not $gitTop) {
  Write-Output "CODEX-CREW: $Path is not in a git repository."
  exit 4
}
$profileFile = Join-Path $gitTop '.crew.json'
if ((Test-Path -LiteralPath $profileFile) -and -not $Force) {
  Write-Output "CODEX-CREW: $profileFile already exists. Use -Force to overwrite it."
  exit 4
}

$projectProfile = [ordered]@{}
$packageFile = Join-Path $gitTop 'package.json'
$pyprojectFile = Join-Path $gitTop 'pyproject.toml'
if (Test-Path -LiteralPath $packageFile -PathType Leaf) {
  $stack = 'Node.js (package.json)'
  try { $package = Get-Content -LiteralPath $packageFile -Raw | ConvertFrom-Json }
  catch {
    Write-Output "CODEX-CREW: Invalid package.json at $packageFile."
    exit 4
  }
  if ($package.scripts.test) { $projectProfile.test = 'npm test' }
  if ($package.scripts.lint) { $projectProfile.lint = 'npm run lint' }
  if (Test-Path -LiteralPath (Join-Path $gitTop 'tsconfig.json') -PathType Leaf) { $projectProfile.typecheck = 'tsc --noEmit' }
  if ($package.scripts.build) { $projectProfile.build = 'npm run build' }
} elseif ((Test-Path -LiteralPath $pyprojectFile -PathType Leaf) -or
          (Test-Path -LiteralPath (Join-Path $gitTop 'requirements.txt') -PathType Leaf)) {
  $stack = 'Python (pyproject.toml or requirements.txt)'
  $pyproject = if (Test-Path -LiteralPath $pyprojectFile -PathType Leaf) { Get-Content -LiteralPath $pyprojectFile -Raw }
  $projectProfile.test = 'pytest'
  if ($pyproject -match '(?m)^\s*\[tool\.ruff[.\]]' -or
      (Test-Path -LiteralPath (Join-Path $gitTop 'ruff.toml') -PathType Leaf) -or
      (Test-Path -LiteralPath (Join-Path $gitTop '.ruff.toml') -PathType Leaf)) { $projectProfile.lint = 'ruff check .' }
  if ($pyproject -match '(?m)^\s*\[\[?tool\.mypy[.\]]' -or
      (Test-Path -LiteralPath (Join-Path $gitTop 'mypy.ini') -PathType Leaf) -or
      (Test-Path -LiteralPath (Join-Path $gitTop '.mypy.ini') -PathType Leaf)) { $projectProfile.typecheck = 'mypy .' }
} elseif (Test-Path -LiteralPath (Join-Path $gitTop 'Cargo.toml') -PathType Leaf) {
  $stack = 'Rust (Cargo.toml)'
  $projectProfile.test = 'cargo test'; $projectProfile.lint = 'cargo clippy'; $projectProfile.build = 'cargo build'
} elseif (Test-Path -LiteralPath (Join-Path $gitTop 'go.mod') -PathType Leaf) {
  $stack = 'Go (go.mod)'
  $projectProfile.test = 'go test ./...'; $projectProfile.lint = 'go vet ./...'
} elseif (Get-ChildItem -LiteralPath $gitTop -File | Where-Object { $_.Extension -in '.sln', '.csproj' }) {
  $stack = '.NET (.sln or .csproj)'
  $projectProfile.test = 'dotnet test'; $projectProfile.build = 'dotnet build'
} else {
  $testsDir = Join-Path $gitTop 'tests'
  if ((Test-Path -LiteralPath $testsDir -PathType Container) -and (Get-ChildItem -LiteralPath $testsDir -Filter '*.ps1' -File)) {
    $stack = 'PowerShell (tests/*.ps1)'
    if (Test-Path -LiteralPath (Join-Path $testsDir 'run.ps1') -PathType Leaf) {
      $projectProfile.test = 'pwsh -NoProfile -File tests/run.ps1'
    }
  } else { $stack = 'no supported stack' }
}
$projectProfile.forbiddenPaths = @('.git/*', '.env', '.env.*', '**/*.pem')
$projectProfile.notes = 'Replace this with project-specific instructions for workers.'
$fileMode = if ($Force) { [IO.FileMode]::Create } else { [IO.FileMode]::CreateNew }
$stream = [IO.File]::Open($profileFile, $fileMode, [IO.FileAccess]::Write)
try {
  $writer = [IO.StreamWriter]::new($stream)
  try { $writer.WriteLine(($projectProfile | ConvertTo-Json)) } finally { $writer.Dispose() }
} finally { $stream.Dispose() }
Write-Output "Detected: $stack. Wrote $profileFile. Review it before running jobs."
