# Tests

The suite installs the crew into a throwaway folder and runs the real scripts end to end.
A small stand-in (`codex-stub.sh`) replaces the Codex CLI, so you need no Codex account
and no quota is used. Your real Claude and Codex settings are never touched.

## Run it

Linux or macOS, with PowerShell 7.5+ and git installed:

```bash
tests/run.sh
```

Windows: run it inside WSL (Ubuntu or another distribution) with PowerShell 7.5+ installed there:

```powershell
wsl bash tests/run.sh
```

Set `PWSH=/path/to/pwsh` to use a specific PowerShell. The last line reads
`RESULT: N passed, M failed`, and the script exits with a non-zero code if anything failed.
A full run takes about two minutes, mostly waiting for a simulated limit to reset.

## What it checks

| Area | Checks |
|---|---|
| Installer | Finishes, copies the scripts, adds the rules once (also on a second run), writes forward-slash paths, sets the status line and the Codex model |
| Usage | Reads Codex's limits from a session log; reports the routing mode |
| Jobs | A read job and a write job in a git worktree finish; token counts are read; two jobs run at once without blocking each other |
| Limits | A job that hits the usage limit is requeued and the limit is remembered |
| Queue | A queued job waits, the dispatcher keeps running after the caller exits, and queued and requeued jobs run after the simulated reset |
| Timeouts | A job past its time limit is stopped, with no leftover processes |
| Display | The jobs board renders; the status line saves Claude's usage and shows the mode |
| Uninstall | Removes the rules and, with `-RemoveFiles`, the crew folder |

## What it does not cover

- Real Codex runs. To try one, install the crew and run a small `bulk` read job.
- The Windows-only code paths (the WMI dispatcher launch, the Node launch of Codex).
  Check those by installing on Windows and queueing a job while Codex is at its limit.
- macOS-specific behaviour has only been checked by reading the code so far.
