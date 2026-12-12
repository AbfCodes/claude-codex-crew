#!/usr/bin/env bash
# Runs the crew test suite on Linux or macOS (or Windows through WSL) in a throwaway folder.
# A stand-in replaces the Codex CLI, so it needs no Codex account and uses no quota.
# Nothing outside the throwaway folder is touched.
#
# Usage:  tests/run.sh
#         PWSH=/path/to/pwsh tests/run.sh    to pick a specific PowerShell 7.5+
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

PWSH_BIN="${PWSH:-$(command -v pwsh || true)}"
if [ -z "$PWSH_BIN" ] && [ -x "$HOME/.local/pwsh/pwsh" ]; then PWSH_BIN="$HOME/.local/pwsh/pwsh"; fi
if [ -z "$PWSH_BIN" ]; then
  echo "PowerShell 7.5+ (pwsh) not found. Install it, or set PWSH=/path/to/pwsh." >&2
  exit 1
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/crewtest.XXXXXX")"
cleanup() {
  pkill -f "$T/home/.claude/codex-crew/codex-dispatc[h]" 2>/dev/null || true
  rm -rf "$T"
}
trap cleanup EXIT

mkdir -p "$T/bin" "$T/home"
git -C "$REPO" ls-files -z -co --exclude-standard | while IFS= read -r -d '' file; do
  [ -f "$REPO/$file" ] || continue
  mkdir -p "$T/pkg/$(dirname "$file")"
  cp "$REPO/$file" "$T/pkg/$file"
done
cp "$HERE/codex-stub.sh" "$T/bin/codex"
chmod +x "$T/bin/codex"
ln -s "$PWSH_BIN" "$T/bin/pwsh"

export HOME="$T/home"
export CLAUDE_CONFIG_DIR="$T/home/.claude"
export CODEX_HOME="$T/home/.codex"
unset OLLAMA_HOST
export PATH="$T/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
# Lets pwsh start on minimal systems without libicu (some WSL and container images).
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1
git config --global user.email test@example.invalid
git config --global user.name test

cd "$T"
"$T/bin/pwsh" -NoProfile -File "$HERE/tests.ps1" -Pkg "$T/pkg"
