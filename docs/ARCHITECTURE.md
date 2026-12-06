# Architecture

Claude Code leads the work. The runner controls each Codex invocation and records its outcome. The jobs board reads those records across local sessions. Scripts and runtime data live in `~/.claude/codex-crew/` after installation.

## Components

| Repository file | Role |
|---|---|
| `.gitignore` | Keeps local runtime artifacts out of Git. |
| `README.md` | Project overview, commands, and configuration reference. |
| `install.ps1` | Checks tools and Codex sign-in, copies scripts, installs Claude rules and the status line, and optionally sets Codex's default model. |
| `uninstall.ps1` | Removes the installed Claude rules and status line. Optionally removes the crew folder and history. |
| `crew/crew.json` | Defaults for tiers, time limits, concurrency, retries, and routing thresholds. |
| `crew/crew-lib.ps1` | Shared configuration, job, usage, routing, and dispatcher helpers. |
| `crew/codex-task.ps1` | Validates briefs, admits or queues jobs, launches Codex, and saves results. |
| `crew/codex-dispatch.ps1` | Polls the queue and launches eligible jobs. |
| `crew/codex-jobs.ps1` | Displays recent jobs or the live board. Shows job details and cleans up finished worktrees. |
| `crew/crew-statusline.ps1` | Reads usage from Claude Code's terminal session data and prints the status line. |
| `crew/crew-usage.ps1` | Prints usage and routing advice, saves desktop usage, and manages handoff notes. |
| `templates/claude-md-block.md` | Rules the installer adds to `~/.claude/CLAUDE.md`. |
| `docs/README.md` | Documentation index. |
| `docs/GUIDE.md` | Setup and daily use for new users. |
| `docs/ARCHITECTURE.md` | Technical reference. |
| `docs/architecture.svg` | Standalone system diagram. |
| `docs/flow.html` | Interactive walkthrough saved from the author's published Claude artifact. |

```mermaid
flowchart LR
    User -->|Request| Claude[Claude Code: plan, brief, review, apply]
    Claude -->|Brief| Runner[Runner: admission and limits]
    Runner -->|Admit| Codex[Codex: up to three jobs]
    Codex -->|Output| Runner
    Runner -->|Patch and report| Claude
    Runner -->|Wait with -Queue or retry| Queue[Queue]
    Queue -->|Pending jobs| Dispatcher[Dispatcher]
    Dispatcher -->|Run queued job| Runner
    Runner -->|Job records| Board[Jobs board]
    Codex -->|Session logs| Usage[Usage and routing]
    Claude -->|Status line or desktop usage card| Usage
    Usage -->|Routing advice| Claude
    Usage -->|Codex usage| Runner
    Usage -->|Codex availability| Dispatcher
    Usage -->|Usage and mode| Board
```

## Job lifecycle

The runner validates new requests before admission. Bad input can exit before creating a job record. Admission checks Codex availability, the global slot count, hard-tier limits, and the one-`write-inplace`-job-per-repo rule. A wait condition is `queued` with `-Queue`; otherwise it is `refused`. A hard-tier rule can refuse a job even with `-Queue`.

An admitted job is `starting` while the runner prepares the prompt and working folder, then `running` when the runner starts the Codex process. Exit zero is `done`; nonzero is `failed` unless an eligible usage-limit failure requeues the job. Setup can also fail before launch. On `timeout`, the runner stops the process tree. The board displays `lost` when a job still says `starting` or `running` but its runner process is gone. It does not write `lost` back to `job.json`.

```mermaid
stateDiagram-v2
    [*] --> queued: waiting allowed
    [*] --> refused: admission denied
    [*] --> starting: admitted
    queued --> starting: dispatcher retries and admission passes
    queued --> refused: retry fails a hard rule
    starting --> running: launches Codex
    starting --> failed: setup fails and is recorded
    starting --> lost: runner gone
    running --> done: exit zero
    running --> failed: nonzero exit without retry
    running --> timeout: time limit reached
    running --> queued: usage limit hit with attempts left
    running --> lost: runner gone
    done --> [*]
    failed --> [*]
    timeout --> [*]
    refused --> [*]
    lost --> [*]
```

## Routing and usage

`Get-CrewMode` takes the higher known usage reading across each plan's five-hour and weekly windows. A reading whose reset has passed counts as zero; a missing reading does not trigger a threshold. Codex is out when either window reaches 98%, a log reports a limit that has not cleared, or a local limit marker is active. The first match below wins.

```mermaid
flowchart TD
    Start[Read effective usage] --> Both{Claude at least 85% and Codex out?}
    Both -->|Yes| BothLow[both-low]
    Both -->|No| Critical{Claude at least 85%?}
    Critical -->|Yes| ClaudeCritical[claude-critical]
    Critical -->|No| Out{Codex out?}
    Out -->|Yes| CodexOut[codex-out]
    Out -->|No| Saver{Claude at least 60%?}
    Saver -->|Yes| ClaudeSaver[claude-saver]
    Saver -->|No| CodexHigh{Codex at least 80%?}
    CodexHigh -->|Yes| CodexSaver[codex-saver]
    CodexHigh -->|No| Normal[normal]
```

These are defaults. Claude reads the mode before tasks and batches. The last 15% of each Claude window is for briefs, reviews, and applying patches. Claude does not start large work that would consume that reserve. `steeringReservePct` documents the policy; `claudeCriticalAt` sets the actual cutoff. The reserve is a Claude instruction, not a runner restriction. The runner enforces Codex's stop threshold and blocks the hard tier at 80% Codex usage even when another routing mode takes precedence.

| Source | How the toolkit reads it |
|---|---|
| Codex session logs | Reads recent `rollout-*.jsonl` files under `~/.codex/sessions/`. Uses `payload.rate_limits.primary` and `.secondary` for usage and resets, plus `rate_limit_reached_type`. |
| Claude terminal status line | Receives session JSON on standard input. Saves `rate_limits.five_hour` and `rate_limits.seven_day` readings. |
| Claude desktop usage card | Claude reads the card with `get_usage` and saves percentages and reset times through `crew-usage.ps1` using `-SetClaude5h`, `-Claude5hResets`, `-SetClaudeWeekly`, and `-ClaudeWeeklyResets`. |

## Data files

| Path in the installed crew folder | Contents |
|---|---|
| `runs/<id>/job.json` | Job record read by the runner, usage display, dispatcher, and board. See the fields below. |
| `runs/<id>/brief.md`, `prompt.md` | The supplied brief, when present, and the prompt prepared for Codex. A waiting job can have a brief but no prompt yet. |
| `runs/<id>/log.txt`, `stderr.txt`, `result.md` | Codex's standard output, standard error, and final response, when produced. A retry reuses the job directory. |
| `runs/<id>/changes.patch`, `wt/` | A binary-capable Git patch if files changed in `write` mode, and the private worktree. Board cleanup removes the worktree and branch but keeps the patch and logs. |
| `claude-usage.json` | `fiveHour`, `fiveHourResets`, `weekly`, `weeklyResets`, `asOf`, and `source`. The reset timestamps are saved in UTC. The usage command flags missing or older-than-30-minute Claude readings. |
| `codex-limited.json` | `until`, `reason`, and `at`. Records a limit detected during a run. If no reset time is known, the runner uses a 30-minute wait. |
| `handoffs/` | Timestamped Markdown notes by project. `-CloseHandoffs` renames open notes to end in `.done.md`. |
| `dispatcher.log` | Background dispatcher starts, waits, queued-job launches, and idle exits. |

| `job.json` fields | Meaning |
|---|---|
| `id`, `name`, `session`, `repo`, `gitTop` | Job identity, label, session, working folder, and Git root if known. |
| `mode`, `tier`, `model`, `effort`, `timeoutMin` | Job mode and selected execution settings. |
| `timeoutRequested`, `escalate`, `base` | Caller options retained for queued runs. |
| `status`, `reason`, `queuedAt`, `started`, `ended`, `durationSec` | Stored state, reason, timestamps, and elapsed seconds. |
| `runnerPid`, `codexPid`, `exitCode`, `tokens`, `attempts` | Process IDs, exit code, reported token count when available, and attempt count. |
| `worktree`, `branch`, `baseCommit`, `repoWasDirty` | Worktree location and branch, starting commit, and whether the project had uncommitted changes. |
| `filesChanged`, `patch`, `cleaned` | Changed paths, patch path if produced, and cleanup flag. |

The board adds `state` when displaying jobs. The shared reader adds `dir` in memory. Neither is a stored job field.

## Concurrency and dispatch

| Named mutex | What it coordinates |
|---|---|
| `Local\codex-crew-registry` | Coordinates runner admission and the initial job record. The defaults are three live jobs across sessions, five hard-tier jobs per day, and one `write-inplace` job per Git root. |
| `Local\codex-crew-dispatcher` | Lets one dispatcher hold the queue loop in the Windows session. |

The runner starts the dispatcher on demand through Windows Management Instrumentation (WMI), using `Win32_Process.Create`. That keeps it independent of the Claude session that queued the job. WMI cannot launch a WindowsApps executable alias, so the runner uses the real `pwsh.exe` under `$PSHOME`.

The dispatcher sorts waiting records by `queuedAt`, checks Codex usage and free slots, then calls the runner with `-RunQueued <id>`. The runner checks admission again. If a limit interrupts a job, the runner can requeue it under the same ID, up to three total attempts by default. A retried `write` job starts with a new worktree. The dispatcher exits after 20 minutes with no queued jobs by default.

## Safety model

| Job mode | Sandbox and working folder |
|---|---|
| `read` | `read-only`; works in the requested folder, including outside Git. |
| `review` | `read-only`; reviews uncommitted changes or a comparison against `-Base`. |
| `write` | `workspace-write`; edits a private Git worktree from `HEAD`. The runner returns a patch for Claude to review, test, and apply or reject. |
| `write-inplace` | `workspace-write`; edits the real repository. The runner prevents overlapping in-place Codex jobs on the same Git root, but not edits by Claude or other tools. |

The runner checks supplied briefs for length and known secret patterns. It is not a complete secret scanner, so do not put secrets in briefs. It prepends the contractor rules to `read`, `write`, and `write-inplace` prompts. Review with a brief uses a separate review prompt with read-only instructions; built-in review without a brief uses the target flag and no custom prompt. The runner does not pass bypass flags or use `danger-full-access`.

## Extending the toolkit

| Change | Where to make it |
|---|---|
| Add a tier | Add the model, effort, and default timeout under `tiers` in `crew.json`. Add its name to the runner's `-Tier` validation set. Check whether escalation or hard-tier limits should apply, then update the tier tables and Claude rules. |
| Add a job mode | Extend the runner's `-Mode` validation set, input and admission checks, prompt and sandbox selection, working-folder rules, and result handling. Update the board if display or cleanup behavior changes. |
| Add a routing mode | Extend `Get-CrewMode` in `crew-lib.ps1`. Set its priority and advice, add any configuration fields, and update the Claude instructions and routing diagram. Put any required enforcement in the runner rather than relying on advice alone. |
