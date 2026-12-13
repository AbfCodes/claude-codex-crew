# Tests

The suite installs the crew into a throwaway folder and runs the real scripts end to end.
A small stand-in (`codex-stub.sh` on Unix, `codex-stub.js` on Windows) replaces the Codex CLI, so you need no Codex account
and no quota is used. A loopback HTTP stub simulates Ollama; no local model download is needed. Your real Claude and Codex settings are never touched.

## Run it

Linux or macOS, with PowerShell 7.5+, git and Node.js installed:

```bash
bash tests/run.sh
```

Windows, with PowerShell 7.5+, Git and Node.js installed:

```powershell
pwsh -NoProfile -File tests/run.ps1
```

On Linux or macOS, set `PWSH=/path/to/pwsh` to use a specific PowerShell. The suite prints
`CHECKS: <ran> of <expected>` and `RESULT: N passed, M failed`. It exits non-zero if a check fails,
a section stops on a terminating error, or the check count differs from the expected count.
Update `$expectedChecks` in `tests/tests.ps1` when you add or remove checks.
A full run takes about two minutes, mostly waiting for a simulated limit to reset.

CI lints all PowerShell scripts on Ubuntu and runs the suite on Ubuntu, macOS and Windows.

## What it checks

| Area | Checks |
|---|---|
| Installer | Finishes, copies the scripts, adds the rules once (also on a second run), writes forward-slash paths, sets the status line and the Codex model |
| Usage | Reads Codex's limits from a session log; reports the routing mode |
| Jobs | A read job and a write job in a git worktree finish; token counts are read; two jobs run at once without blocking each other |
| Limits | A job that hits the usage limit is requeued and the limit is remembered |
| Local | Uses the tagged crew model and local flags; checks fallback, the separate slot, and dispatch while Codex is limited |
| Queue | A queued job waits, the dispatcher keeps running after the caller exits, and queued and requeued jobs run after the simulated reset |
| Timeouts | A job past its time limit is stopped, with no leftover processes |
| Display | The jobs board renders; the status line saves Claude's usage and shows the mode |
| Prune | Removes old finished jobs, keeps recent and active jobs, and previews without deleting anything |
| Uninstall | Removes the rules and, with `-RemoveFiles`, the crew folder |

## What it does not cover

- Real Codex runs. To try one, install the crew and run a small `bulk` read job.
