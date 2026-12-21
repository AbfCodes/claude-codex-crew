# Claude Code and Codex Crew

[![CI](https://github.com/AbfCodes/claude-codex-crew/actions/workflows/ci.yml/badge.svg)](https://github.com/AbfCodes/claude-codex-crew/actions/workflows/ci.yml)

**[Handbook (interactive)](docs/handbook.html)** · **[Master overview (interactive)](docs/overview.html)** · **[Roadmap](ROADMAP.md)** ([interactive](docs/roadmap.html))

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Changelog](CHANGELOG.md) · [MIT License](LICENSE)

Claude Code plans the work, writes briefs, reviews and tests changes, and applies approved patches. The runner sends suitable work to optional local models through Ollama, saving Codex and Claude usage. Codex handles larger jobs, and jobs can queue until their provider is available. A live jobs board shows work across local sessions.

## Documentation

Read in this order (the [documentation index](docs/README.md) has the full list):

- [Guide: start here](docs/GUIDE.md)
- [Handbook](docs/handbook.html): interactive how-to with setup checklist, command builder, every command and troubleshooting (open the file in a browser)
- [Master overview](docs/overview.html): one interactive page with the whole system (open the file in a browser)
- [Architecture and technical reference](docs/ARCHITECTURE.md)
- [Internals: for nerds](docs/INTERNALS.md)
- [Tests](tests/README.md): an end-to-end suite that needs no Codex account
- [Roadmap](ROADMAP.md): where the project is heading after v0.2

## Requirements

- Windows 10 or 11, macOS or Linux
- PowerShell 7.5 or later
- Git on your PATH. Node.js and npm are only needed for the npm version of Codex.
- Codex CLI installed and signed in with your ChatGPT account:

  ```powershell
  npm install -g @openai/codex
  codex login
  ```

- Claude Code in the desktop app's Code tab, the CLI, or an IDE extension
- Optional: Ollama for local jobs. See [Using local models](docs/GUIDE.md#using-local-models).

## Install

```powershell
git clone https://github.com/AbfCodes/claude-codex-crew.git claude-codex-crew
Set-Location ./claude-codex-crew
pwsh -NoProfile -File ./install.ps1
```

The installer makes these changes for the current user. Set `CLAUDE_CONFIG_DIR` or `CODEX_HOME` to use a different Claude or Codex folder.

| What changes | Default and switches |
|---|---|
| `~/.claude/codex-crew/` | Copies the crew scripts and rules template. Updates the version in `crew.json` while preserving other settings unless you pass `-ResetConfig`. |
| `crew` command | Installs `crew.cmd` in `%LOCALAPPDATA%\Microsoft\WindowsApps` on Windows. On macOS and Linux, add the alias printed by the installer to your shell profile. |
| `~/.claude/CLAUDE.md` | Creates the file if needed and adds or replaces the rules between the crew markers. |
| `~/.claude/settings.json` | Sets the terminal status line to run `crew-statusline.ps1`. Keeps a different status line unless you pass `-ForceStatusLine`. |
| `~/.codex/config.toml` | Changes only with `-SetCodexModel`, which sets the default model to the standard tier's model. |
| User scheduler | `-Heartbeat` adds a check every ten minutes to restart a stopped dispatcher when jobs are queued. Uninstall removes it. |

The installer backs up existing `CLAUDE.md`, `settings.json`, and `config.toml` files before writing them, when applicable. Backups sit beside the originals as `<file>.bak-<timestamp>`. It does not back up overwritten files in the crew folder, including `crew.json` if you reset it.

Start a new Claude Code session to load the rules. To update, run these commands from the cloned repo:

```powershell
git pull
pwsh -NoProfile -File ./install.ps1
```

## How it works

1. Claude writes a brief with the goal, allowed files, constraints, and tests to run.
2. The runner checks usage and limits, then selects the tier's model and effort and the mode's sandbox. By default, three Codex jobs and one local job can run at once, and at most five hard-tier jobs can start per day.
3. Ollama gets `bulk` and `standard` jobs by default when ready. Use `-NoLocal` to force Codex. In `write` mode either worker uses a private Git worktree; the runner returns a patch if files changed.
4. Claude reads the whole diff and runs the tests before applying the patch with `git apply --3way` or rejecting it.

For write jobs, `-AllowedFiles "a.py,src/*"` limits changes to comma-separated repo-relative paths or case-insensitive wildcards. The runner discards out-of-scope changes unless the path was already dirty before a `write-inplace` job, and strips newly introduced UTF-8 BOMs from text files automatically.

Run `crew init` once per repository to create a starter `.crew.json` with detected verification commands and default forbidden paths. Review it before running jobs. The profile can provide an `allowedPaths` default and a `forbiddenPaths` list that takes precedence even over explicit `-AllowedFiles`. See [Project profiles](docs/GUIDE.md#project-profiles).

### Tiers

| Tier | Model @ effort | Use for | Time limit |
|---|---|---|---|
| `local` | crew-qwen3.5-4b:latest @ medium | summaries, extraction, renames, boilerplate, small single-file edits | 15 min |
| `local-plus` | crew-qwen3.5-9b:latest @ medium | small features, tests, docs in one or two files | 25 min |
| `bulk` | gpt-6-luna @ medium | summaries, extraction, boilerplate, simple edits | 10 min |
| `standard` | gpt-6.2-sol @ medium | everyday features, fixes, tests | 20 min |
| `review` | gpt-6.2-sol @ high | code review, second opinions | 15 min |
| `hard` | gpt-6.2-astra @ high | hard multi-file bugs, tricky algorithms, security | 30 min |

`-Escalate` raises review or hard to xhigh, only after high has failed.

### Job modes

| Mode | What Codex may do |
|---|---|
| `read` | Read only: research, diagnosis, summaries. Works outside git too. |
| `review` | Review uncommitted changes (or `-Base <branch>`), read only. With `-BriefFile`, the brief adds focus. |
| `write` | Edit a private git worktree on branch `codex/<id>`; the runner prints the patch path. |
| `write-inplace` | Edit the real repo, one job per repo at a time, only when nothing else (Claude included) edits it. |

### Routing modes

Claude checks `crew-usage.ps1` at the start of each task and before each batch. The thresholds apply to either the five-hour or weekly window. A window counts as empty after its reset time. By default the runner treats Codex as at its limit at 98% usage or when Codex reports a limit. Both-low means Claude is critical and Codex is at its limit.

| Mode | When | What changes |
|---|---|---|
| `normal` | both have room | Local models first for suitable jobs, then Codex |
| `claude-saver` | Claude ≥ 60% or over weekly pace | Claude only plans, writes briefs, reviews and applies patches; delegate other work to local models or Codex. Keep replies short and use only Haiku or Sonnet helpers. |
| `claude-critical` | Claude ≥ 85% | Only review finished Codex jobs, apply or reject patches, write short briefs and queue work with `-Queue`. No hands-on work or long explanations. Save a handoff note with `crew-usage.ps1 -Handoff` before the window runs out and tell the user when Claude resets. |
| `codex-saver` | Codex ≥ 80% or over weekly pace | Send bulk and standard work to local models when ready; review only risky changes. The runner blocks the hard tier. |
| `codex-out` | Codex at its limit | Use local models for suitable jobs; queue Codex-only work with `-Queue`. |
| `both-low` | Claude ≥ 85% and Codex at its limit | Follow `claude-critical` and tell the user both reset times. |

**Steering reserve:** Claude keeps the last 15% of its five-hour and weekly windows for steering Codex: writing briefs, reviewing work and applying patches. It never starts large Claude-side work that would eat into the reserve, even if Codex is at its limit.

Usage and the board flag a plan as over weekly pace when it has used more than the elapsed share of the week plus 10 percentage points by default. When stopping with work left, Claude saves a handoff and schedules a one-time desktop resume five minutes after its five-hour reset, or reports the reset time in terminal sessions.

### Queue and handoffs

Pass `-Queue` to let a job wait for its provider or a free slot. Exit code `6` means queued, not finished. The runner starts `codex-dispatch.ps1` in the background when needed. The dispatcher tries the oldest eligible jobs first. Local jobs can run while Codex is at its limit. The dispatcher log is `dispatcher.log` in the crew folder.

A job that hits the Codex limit mid-run is automatically requeued, up to the configured attempt limit. It can restart on a local tier if eligible, or on Codex after the reset.

Use `crew usage -Handoff "What is done, what is queued, what to review next" -Project my-project` to leave a note. `crew status` lists open notes. Read them first when you resume, then run `crew usage -CloseHandoffs`.

## Where usage numbers come from

- **Codex:** Usage percentages and reset times come from Codex's session logs in `~/.codex/sessions`.
- **Claude:** In the terminal, the crew status line saves the numbers automatically. In the desktop app, Claude reads the usage card with `get_usage` and saves the percentages and reset times using `crew usage` with `-SetClaude5h`, `-Claude5hResets`, `-SetClaudeWeekly`, and `-ClaudeWeeklyResets`.

## Everyday commands

```powershell
crew status
crew jobs
crew jobs -Watch
crew show JOB_ID
crew cancel JOB_ID
crew clean JOB_ID
crew doctor
crew version
```

`-Watch` refreshes the board until you press Ctrl+C. Replace JOB_ID with a job ID or a unique prefix. `crew show` displays the brief, result, and available diff summary. `crew cancel` cancels only a queued job; an unknown ID or a job that is not queued exits with code 4. `crew clean` removes a finished write job's worktree and branch but keeps its patch and logs. Use `crew clean finished` to clean all finished write jobs.

Run `crew prune` to delete old finished jobs, including patches and logs. Use `-OlderThanDays 7` to override the retention period and `-DryRun` to preview without deleting anything.

The installer runs `crew doctor` in read-only mode. It reports missing optional tools as well as required ones and exits `1` if any check needs action. Run `crew doctor -Fix` to prepare missing local models, repair the heartbeat or rules block, and remove stale locks. See `crew help` for all commands; the individual scripts still work.

From the target repo, with the brief saved as `brief.md`, run a standard worktree job:

```powershell
crew run -Name 'Fix parser test' -Repo . `
  -Mode write -Tier standard -BriefFile ./brief.md -Session my-project -Queue
```

If `crew` is not on PATH, replace `crew run` with `pwsh -NoProfile -File "$HOME/.claude/codex-crew/codex-task.ps1"` (adjust the directory for `CLAUDE_CONFIG_DIR`).

| Runner exit code | Meaning |
|---|---|
| `0` | Done |
| `1` | Failed |
| `2` | Timed out |
| `3` | Refused by a limit |
| `4` | Bad input |
| `5` | Codex at its usage limit; rerun with `-Queue` |
| `6` | Queued or requeued |

## Control Room

See every project the crew works on in one local app: what needs you, what is running, and how each project is doing. Simple mode gives plain summaries and next steps; Advanced adds timelines, patches, logs, metrics and the event log.

```powershell
crew app
```

On Windows you can also open **Crew Control Room** from the Start menu. The app never applies patches or runs jobs; it gives you the command to copy. Stop it with `crew app -Stop`. See the [guide](docs/GUIDE.md#open-the-control-room) and the [design](docs/CONTROL-ROOM.md).

## Telemetry

The crew keeps a local record of every job (timings for each step, tokens per second, routing, guard results), system snapshots (CPU, RAM, GPU memory, power) and network checks in `<crew>/telemetry/`, so you can see why work is slow. Nothing leaves your computer, and prompts, briefs, code, diffs and results are never stored. Turn it off with `"telemetry": { "enabled": false }` in `crew.json`. Pass `-Category` to the runner (docs, tests, feature, bugfix, refactor, review, summary, research) or let it guess from the brief.

## Analytics and model scorecard

```powershell
crew analyze -Since 7d          # median and p90 per provider and tier, queue wait, phases, tokens/sec, slowest jobs with a likely cause
crew analyze -Job <id>          # one job's timeline with system and network state around it
crew analyze -Scorecard         # model x category: acceptance, clean acceptance, guard violations, escalations, verdict
crew analyze -Weekly            # jobs by provider, usage against pace, work moved to local models
crew analyze -Export bundle.zip # redacted bundle for sharing
crew verdict <id> -Result accepted|accepted-with-fixes|rejected [-Reason "<why>"] [-TestsPassed]
```

Claude records a verdict after reviewing each job. The scorecard marks each model and category reliable (at least 5 verdicts, 80% or more accepted clean, no guard violations), use with review (50 to 80%), avoid (under 50%) or not enough data; thresholds live under `scorecard` in `crew.json`. With `routing.useScorecard` set to `true` (off by default), local work in an "avoid" category goes to Codex instead. The Control Room shows the same data in its Analytics section. See [docs/TELEMETRY.md](docs/TELEMETRY.md).

## Customising

Edit `~/.claude/codex-crew/crew.json` to change the defaults:

| Field | What it controls |
|---|---|
| `maxConcurrent`, `maxLocalConcurrent`, `hardPerDay` | Concurrent Codex jobs, concurrent local jobs, and hard-tier jobs per day (3, 1 and 5). |
| `ollamaUrl`, `routing.localFallback` | Ollama address (overridden by `OLLAMA_HOST`) and whether bulk and standard can fall back to local models. |
| `routing.localFirst`, `routing.weeklyPaceMargin` | Prefer ready local tiers by default (`true`); weekly pacing margin in percentage points (10). |
| `maxTimeoutMin`, `maxBriefChars` | Cap on a requested timeout (45 minutes) and maximum brief length (40,000 characters). |
| `maxLimitRetries`, `dispatcherIdleExitMin` | Maximum job attempts when Codex hits a usage limit (3), and minutes the dispatcher waits with an empty queue before exiting (20). |
| `pruneAfterDays` | Number of days to keep finished jobs when running `-Prune` (14). |
| `routing.claudeSaverAt`, `routing.claudeCriticalAt` | Claude usage thresholds (60% and 85%). |
| `routing.steeringReservePct` | Records the 15% steering reserve. The routing code uses `routing.claudeCriticalAt` to decide when it begins. |
| `routing.codexSaverAt`, `routing.codexStopAt` | Codex usage thresholds for blocking the hard tier and stopping new jobs (80% and 98%). |
| `tiers` | Each tier's `model`, `effort`, and `timeoutMin`. Model names change over time; update the tier entries when OpenAI renames models. |

## Uninstall

From the cloned repo, run:

```powershell
pwsh -NoProfile -File ./uninstall.ps1
```

This backs up the files it changes, removes the crew rules and the crew status line, and leaves Codex CLI and its settings untouched. It does not restore a previous status line or undo `-SetCodexModel`. Add `-RemoveFiles` to also delete the installed crew folder, including job history.

## Limits of the approach

This works only in local Claude Code sessions on the computer where you installed it. It does not work in claude.ai chat, the desktop app's Chat tab, or cloud sessions.

Worktree jobs start from the last commit and do not see uncommitted changes. A fresh worktree may not have the dependencies needed to build or test. Claude can run those checks in the main repo after applying the reviewed patch if they cannot run in the worktree.

## Tests

Run `tests/run.sh` on Linux or macOS, or `wsl bash tests/run.sh` on Windows. It installs the
crew into a throwaway folder, replaces Codex with a stand-in and checks the installer, jobs,
locking, limits, queue, dispatcher, timeouts, board, status line and uninstall. See
[tests/README.md](tests/README.md). Run it before committing changes to the scripts.

## License

This project is licensed under the [MIT License](LICENSE).

## Disclaimer

This is an independent project. It is not affiliated with or endorsed by Anthropic or OpenAI. Claude, Claude Code, Codex, and ChatGPT are trademarks of their respective owners. You need your own subscriptions and must follow their terms of use.
