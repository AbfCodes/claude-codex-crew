#!/bin/sh
# Stand-in for the Codex CLI, for testing the crew scripts on Linux without using Codex.
case "$1 $2" in
  'login status') echo 'Logged in using ChatGPT (stub)'; exit 0 ;;
  'auth status') echo '{"loggedIn":true}'; exit 0 ;;
  '--version ') echo 'codex-cli stub'; exit 0 ;;
esac
printf '%s\n' "$@" >> "$HOME/stub-args.log"
out=""; prev=""; local_model=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then out="$a"; fi
  if [ "$a" = "--oss" ]; then local_model=1; fi
  prev="$a"
done
cat > /dev/null
sleep "${STUB_SLEEP:-2}"
if [ -z "$local_model" ] && [ -f "$HOME/stub-limit" ]; then
  echo "ERROR: You've hit your usage limit. Try again at 11:00 PM." >&2
  exit 1
fi
if [ -n "$STUB_WRITE_BOM" ]; then printf '\357\273\277print(2)\n' > "$STUB_WRITE_BOM" || exit 1; fi
if [ -n "$STUB_EXTRA" ]; then printf 'extra\n' > "$STUB_EXTRA" || exit 1; fi
if [ -n "$STUB_BOM_FROM" ]; then
  tmp=$(mktemp) || exit 1
  trap 'rm -f -- "$tmp"' EXIT
  { printf '\357\273\277' && cat -- "$STUB_BOM_FROM"; } > "$tmp" && cat -- "$tmp" > "$STUB_BOM_FROM" || exit 1
fi
if [ -n "$STUB_FORCE_ADD" ]; then git --literal-pathspecs add -f -- "$STUB_FORCE_ADD" || exit 1; fi
if [ -n "$out" ]; then
  printf '## Changed files\nnone\n## Verified\nstub run\n## Not verified\nnone\n## Questions\nnone\n' > "$out"
fi
echo "tokens used"
echo "1,234"
exit 0
