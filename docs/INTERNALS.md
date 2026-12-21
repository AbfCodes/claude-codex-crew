# Internals: for nerds

The crew is a local file-backed job runner, not a service account or a second chat system. Claude plans, writes briefs, reviews diffs and integrates. Ollama handles suitable labour first; Codex handles the rest. An unattended heartbeat recovers the dispatcher, not the Claude conversation.

## Components and boundaries

```mermaid
flowchart LR
    subgraph Setup
      Install[install.ps1] --> Schedule[crew-heartbeat-schedule.ps1]
      Uninstall[uninstall.ps1] --> Schedule
      Template[templates/claude-md-block.md] --> Install
      Install --> ClaudeFiles[CLAUDE.md and settings.json]
      Install --> CodexFiles[Optional Codex config.toml]
      Schedule --> OS[Task Scheduler / launchd / cron]
    end
    subgraph Crew
      Usage[crew-usage.ps1] --> Shared[crew-lib.ps1]
      Status[crew-statusline.ps1] --> Shared
      Board[codex-jobs.ps1] --> Shared
      Runner[codex-task.ps1] --> Shared
      Dispatch[codex-dispatch.ps1] --> Shared
      Beat[crew-heartbeat.ps1] --> Shared
      Shared --> Settings[crew.json]
      Shared --> UsageFiles[claude-usage.json and codex-limited.json]
      Shared --> Control[dispatcher-env.json and lock / gate files]
      Shared <-->|Read jobs| RunFiles[job.json, brief.md, prompt.md, log.txt, stderr.txt, result.md, changes.patch, wt/]
      Runner --> RunFiles
      Usage --> Notes[handoffs/*.md and *.done.md]
      Dispatch --> DispatchLog[dispatcher.log and .1]
      Beat --> BeatLog[heartbeat.log and .1]
      Beat -->|Start if stopped| Dispatch
      Dispatch -->|RunQueued| Runner
    end
    ClaudeFiles --> Claude[Claude Code CLI or desktop]
    Claude -->|Brief| Runner
    Claude -->|Usage card and handoffs| Usage
    Claude -->|Usage JSON on stdin| Status
    OS -->|Every ten minutes| Beat
    Runner --> CLI[Codex CLI, native or Node.js entry point]
    CLI -->|Hosted worker| Cloud[Codex service]
    CLI -->|OSS worker| Ollama[Ollama server]
    Shared -->|Tags and model creation| Ollama
    CLI --> Sessions[Codex sessions / rollout-*.jsonl]
    Sessions --> Shared
    Runner --> Git[Git and project worktrees]
    Board --> Git
    Claude -->|Apply approved patch| Git
    Shared --> Launch[WMI / setsid / nohup]
    Launch --> Dispatch
    Tests[tests/run.ps1 or run.sh] --> Suite[tests/tests.ps1]
    Suite --> Crew
    Stubs[tests/codex-stub.js or codex-stub.sh] --> Suite
```

The runner runs under the user's account. File paths are local; the hosted inference path uses the signed-in Codex CLI. The Ollama path still uses that CLI for the sandbox and result protocol, but selects `--oss --local-provider ollama`. Claude's desktop resume is a separate one-time task created by Claude under the installed rules.

## One write job

```mermaid
sequenceDiagram
    participant Claude as Claude Code
    participant R as Runner
    participant F as Crew files
    participant O as Ollama
    participant D as Dispatcher
    participant G as Git
    participant C as Codex CLI
    Claude->>R: Write brief, request write / standard
    R->>R: Validate repo, tier, brief length and mode
    R->>F: Acquire registry.lock and read jobs, config, usage
    opt Automatic local candidate
      R->>O: GET /api/tags
    end
    alt Ollama responds and local route is enabled
      R->>R: Map standard to local-plus; record original tier and reason
    else Codex-only or Ollama unavailable
      R->>R: Keep Codex standard
    end
    alt Must wait and queue is allowed
      R->>F: Save queued job and brief, release lock
      R->>D: Ensure dispatcher is running
      D->>R: Retry same job ID when eligible
    else Admitted
      R->>F: Save starting job and release lock
      opt Local tag missing and base present
        R->>O: Create crew model with fixed num_ctx
      end
      R->>G: Create private worktree from HEAD on codex/id
      R->>C: Send prompt on stdin; capture output and enforce timeout
      opt OSS invocation
        C->>O: Local inference
      end
      C-->>R: Exit, stdout, stderr and result message
      R->>G: Stage worktree changes and write binary-capable diff
      R->>F: Store job status, metrics, logs, report and patch
      R-->>Claude: Print outcome and patch path
      Claude->>Claude: Review full diff and decide whether to integrate
      Claude->>G: Apply approved patch with git apply --3way, then verify
    end
```

A blocked job without `-Queue` exits without running. Worktrees begin at committed `HEAD`, not the live tree's uncommitted state. `write-inplace` skips the private copy and is serialized per Git root across providers. Read and review use read-only execution. Review with no brief uses the CLI's built-in target; a custom review brief carries the target in text.

### Project profile

For `read`, `write` and `write-inplace`, the runner reads `.crew.json` from the source git root, before preparing any worker worktree. Invalid JSON exits with code `4`. `job.json` records a Boolean `profile` and the resolved `allowedFiles`; a queued attempt keeps those allowed paths but rereads the profile for current commands, notes and forbidden paths. The verification commands and notes are appended to `prompt.md`, not run by the runner. The profile does not change tier selection.

Both write modes classify changed Git paths against `forbiddenPaths` first and record matches in `job.json` as `forbidden`. They use the same guard as out-of-scope changes, including its protection of pre-existing files in in-place mode.

## Routing decisions

```mermaid
flowchart TD
    Usage[Read effective five-hour and weekly usage] --> Pace[For each active week: reset minus 7 days, then compute elapsed percent]
    Pace --> Flags[Claude critical: 85%; Claude saver: 60% or over pace; Codex saver: 80% or over pace]
    Flags --> Out[Codex out: 98%, active marker or reported limit]
    Out --> Display[Show first match: both-low, Claude critical, Codex out, Codex saver, Claude saver, normal]
    Out --> Fixed{Review, hard or NoLocal?}
    Fixed -->|Yes| Codex[Select Codex]
    Fixed -->|No| Explicit{Explicit local tier?}
    Explicit -->|Yes| Ready{Ollama ready?}
    Explicit -->|No| Eligible{Bulk or standard, and localFirst or enabled saver/out fallback?}
    Eligible -->|No| Codex
    Eligible -->|Yes| Tags{Ollama ready?}
    Tags -->|No| Codex
    Tags -->|Yes| Map[Bulk to local; standard to local-plus]
    Map --> Local[Local provider: check slots, then model tag/base]
    Ready -->|Yes| Local
    Ready -->|No| Wait[Queue or refuse]
    Codex --> Free{Codex available and slot free?}
    Free -->|No| Wait
    Free -->|Yes| Hard{Hard in saver or daily cap met?}
    Hard -->|Yes| Refuse[Refuse even with Queue]
    Hard -->|No| Admit[Admit unless in-place repo busy]
    Local --> Admit
```

Pacing compares **used > elapsed + margin** on an active seven-day window. Use UTC for the subtraction so daylight saving changes do not shift the window. Elapsed is floored at zero. A missing percentage or reset time does not produce a pace; an expired window counts as empty. Pacing alone does not trigger the steering reserve or a Codex stop. The runner checks Codex saver independently of the mode shown, including when Claude is critical. A responsive `/api/tags` endpoint is the availability signal; a missing base model refuses local setup with a pull hint. A saturated local slot waits rather than silently spending Codex usage. `-NoLocal` persists in the job record, and queued automatic routing is evaluated again on every attempt.

## Dispatcher and heartbeat

```mermaid
flowchart TD
    D[Dispatcher starts and loads saved environment] --> Lock{Acquire dispatcher lock?}
    Lock -->|No| Exit[Exit]
    Lock -->|Yes| Read[Read config, jobs and usage]
    Read --> Queue{Any queued jobs?}
    Queue -->|No| Idle{Idle limit reached?}
    Idle -->|Yes| Exit
    Idle -->|No| Sleep[Sleep 30 seconds]
    Queue -->|Yes| Slots[Sort oldest first and count free slots by provider]
    Slots --> Pass[Check projected route, readiness and usage]
    Pass --> Start[Launch eligible runners with RunQueued; decrement projected slots]
    Start --> Sleep
    Sleep --> Read
    Tick[OS tick] --> Cleanup[Remove unlocked lock files with no living owner]
    Cleanup --> Restart{Jobs queued and dispatcher stopped?}
    Restart -->|Yes| Spawn[Start dispatcher without replacing environment snapshot]
    Restart -->|No| Actions{Did heartbeat act?}
    Spawn --> Actions
    Actions -->|Yes| Log[Append one line and rotate heartbeat log if needed]
    Actions -->|No| Quiet[Exit quietly]
```

The dispatcher makes a best-effort scheduling pass, not a reservation. The runner repeats the checks under the registry lock, so simultaneous callers cannot oversubscribe a provider. The heartbeat starts a detached usage refresh. The usage view and status line can also restart the dispatcher on demand.

## Control Room

[CONTROL-ROOM.md](CONTROL-ROOM.md) holds the design and the full server contract. `crew-dashboard.ps1` serves the files in `crew/app/` from a fixed list and a non-cached snapshot at `GET /api/state`. `crew-projects-lib.ps1` groups jobs into projects, derives health and alerts, and keeps project details and dismissed alerts in `projects.json`. `crew-app.ps1` starts the server without a window, records it in `locks/control-room.json` and opens the app window. It reads existing usage snapshots/session logs, crew configuration, run records, dispatcher status and log tail, and open handoffs. Usage and routing use the shared crew helpers. Ollama is probed only on loopback, without a proxy or redirects, the Windows heartbeat registration check is cached for one minute, and usage readings for ten seconds.

`crew-usage-refresh.ps1` runs under the `usage-refresh` lock and reads Codex app-server limits and Claude's zero-cost `/usage` output with a 20-second deadline per plan. It atomically saves live readings in `codex-usage.json` and `claude-usage.json`; the newest live or fallback reading wins. Per-plan errors and retry times are kept in `locks/usage-refresh.json` without CLI output. Failures back off for 3, 6, 12, then 30 minutes; a Claude response that used a turn or cost money pauses Claude refreshes for 24 hours.

The dashboard refreshes every three minutes after a recent state poll, or every minute with a running task. The job runner and heartbeat also trigger refreshes, and System's **Refresh now** requests one via the protected POST route. `crew status` and `crew usage` wait up to eight seconds for a refresh if a reading is missing or older than five minutes; the terminal status line never waits for one. Readings older than 15 minutes remain visible but do not raise usage alerts. An active Codex limit marker still raises an alert.

Jobs store their `projectKey` at creation. The registry preserves job-to-project assignments after run folders are pruned, until the job ID's date falls outside telemetry retention (30 days by default). Git origin probes time out after three seconds, run outside the registry lock, and are cached per path for five minutes even after a failure.

`GET /api/state?job=<id>` adds the selected run's `brief.md` and `result.md` (up to 20,000 characters each) only for an existing, exact-format ID. The write endpoints are `POST /api/projects/<id>` and `POST /api/alerts/dismiss`, which need a same-origin request with the `X-Crew-App` header and change only `projects.json`. State also clears dismissals after confirmed recovery. The default listener is `127.0.0.1:4777`; `-BindAddress ::1` selects IPv6 loopback. There are no wildcard bindings, and the handler rejects non-loopback endpoints and unexpected `Host` headers.

The launcher compares the server's startup build hash with the installed files. On a mismatch it restarts only a server it owns. The launcher and uninstaller share the PID, command-line and start-time checks before stopping a server.

## Telemetry

`crew-telemetry.ps1` (dot-sourced by `crew-lib.ps1`) appends one JSON object per line to `<crew>/telemetry/<stream>-YYYYMMDD.jsonl` (UTC date). Every line has `ts` in Unix milliseconds. Writes open the file with shared read/write, retry once after 10 ms and are then dropped: telemetry never fails or blocks a job.

- `events`: `job.requested`, `job.queued` (`reason`: `ollama_unavailable`, `local_slots`, `codex_limit`, `codex_slots`, `repo_busy`), `job.dispatched`, `job.started`, `phase.end` (`name`, `durationMs`; phases `lock_wait`, `routing`, `worktree_create`, `model_ensure`, `prompt_build`, `worker_run`, `collect`, `guard_check`, `patch_write`) and `job.ended`. `job.ended` carries status, `totalMs` (active time, carried across usage-limit retries), `queueWaitMs`, provider, model, tier, mode, category, routing reason, `fallbackFrom`, attempts, exit code, tokens, tokens per second, diff counts, patch bytes and guard counts; local jobs add `ollamaPsBefore`/`ollamaPsAfter` (`sizeMB`, `vramMB`).
- `system`: CPU, RAM, GPU (via `nvidia-smi` when present), free disk on the crew and repo drives, AC/battery, the power plan as a built-in label or `custom`, Ollama state and running crew jobs. Written at job start and end by a detached `crew-snapshot.ps1` process (started in the crew folder), and on each heartbeat.
- `network`: DNS, TCP and time to first byte for `telemetry.endpoints` plus the Ollama URL, probed concurrently under one deadline. `offline` reflects external endpoints only. The bandwidth download runs only from the heartbeat, at most every `bandwidthProbeMinutes`.

Diff statistics come from bounded `git diff --numstat` calls with external diff and text conversion disabled. Ollama model names other than configured tier models are recorded as `other`. The heartbeat deletes dated files older than `retentionDays` (skipped when the value is not a positive integer). `telemetry.enabled: false` or `CREW_TELEMETRY=0` disables everything; the opt-out is stored on queued jobs as `telemetryOptOut`. `job.json` gains `category`, `categoryInferred` and `telemetry` (`totalMs`, `activeMs`, `queueWaitMs`, `queuedTs`, `phases`).

## Analytics and scorecard

`crew-analyze-lib.ps1` holds the logic; `crew-analyze.ps1` is the CLI (`-Since Nd|Nh`, `-Job`, `-Scorecard`, `-Weekly`, `-Export <.json|.zip>`, `-Json`). Jobs are rebuilt from events plus `job.json`, so pruned records still count. Durations for slow-job selection are end to end (`totalMs + queueWaitMs`); a job is slow above its tier's p90 or twice its tier median. Cause rules: `queue` (wait over half the elapsed time), `gpu-spill` (the job's own model larger than its VRAM share in `/api/ps`, or `model_ensure` over 30 s), `slow-model` (`worker_run` over 60% and tokens/sec under half the model median; adds `throttling` at GPU 83 C or more and `battery` when on battery during the job), `network` (the provider's endpoint failed at DNS, TCP, the HTTP request, a timeout or a 5xx, or TTFB over 1500 ms within 10 minutes), `contention` (`lock_wait` over 20% or 30 s).

`crew verdict` (`codex-jobs.ps1 -Verdict`) writes `verdict {result, reason, testsPassed, ts}` to a finished job's `job.json` and a `job.reviewed` event without the reason. The scorecard groups by model and category over verdicted jobs: acceptance (accepted plus accepted-with-fixes), clean acceptance (accepted), guard violations per job (`outOfScope` plus `bomStripped`), escalation rate (a `fallbackFrom` to a stronger tier), median time and tokens/sec, and a verdict from `scorecard.minJobs`, `reliableCleanPct` and `reviewPct`, compared with integer counts. With `routing.useScorecard`, the runner checks the local tier's model and the job's category at submission; `avoid` routes to `bulk` (from `local`) or `standard` (from `local-plus`) with routing reason `scorecard-avoid`.

The Control Room serves `GET /api/analytics?since=24h|7d|30d` (1 hour to 90 days), cached for 60 seconds per range and project, with downsampled series, slow jobs and the scorecard; the page draws it as inline SVG. Exports keep numbers, fixed labels and configured model names only.

## Job states

```mermaid
stateDiagram-v2
    [*] --> Routing
    Routing --> Routing: bulk or standard maps to local tier
    Routing --> queued: temporarily blocked and queue allowed
    Routing --> refused: admission denied
    Routing --> starting: slot granted
    queued --> Routing: retry with original tier and NoLocal setting
    starting --> refused: local model setup unavailable
    starting --> failed: worktree setup fails
    starting --> running: worker spawned
    running --> done: worker exits zero
    running --> failed: worker fails or attempts exhausted
    running --> timeout: process tree killed
    running --> queued: Codex usage limit with attempts remaining
    starting --> lost: board only, missing PID
    running --> lost: board only, missing PID
```

Fallback is a routing choice, not a separate stored state. When Codex hits a plan limit mid-run, the runner records the reset, keeps the job ID and brief, and removes the interrupted worktree. A later attempt may choose Ollama or Codex. A timed-out or lost job is not automatically requeued. Done means the worker finished, not that Claude applied the patch.

The encoding guard checks existing UTF-8 text for invalid UTF-8 and newly introduced mojibake. It restores the job's starting HEAD bytes or, for dirty in-place files, the captured pre-job bytes. Findings without a known original are reported without restoration. Local workers run with `PYTHONUTF8=1`.

The deletion guard compares against the same baseline and warns when the share of deleted lines exceeds `guards.maxDeletePct` or a Markdown heading disappears. It leaves the edits in place; `-AllowLargeDeletes` suppresses the check, including on queued runs.

After output guards, the runner checks added lines in the saved patch or the diffs for files changed by an in-place job. Briefs and patches share the same secret patterns; entropy checks only apply to added assignments in `.env`, `*.env`, or `.env.*` files. A finding keeps the worker status and patch unchanged, but the report lists the rule and location with a masked preview instead of offering an apply command. In-place edits are already on disk and are not reverted by this scan.

## Data model

```mermaid
classDiagram
    class Job {
      id, name, session, repo, gitTop, projectKey
      mode, tier, provider, fallbackFrom, routingReason, noLocal
      model, effort, timeoutMin, timeoutRequested, escalate, base
      status, reason, queuedAt, started, ended, durationSec
      runnerPid, codexPid, exitCode, tokens, attempts
      worktree, branch, baseCommit, repoWasDirty, filesChanged, patch, cleaned
    }
    class ClaudeUsage {
      fiveHour, fiveHourResets, weekly, weeklyResets, asOf, source
    }
    class CodexUsage {
      primary, secondary, rate_limit_reached_type, timestamp
    }
    class LimitMarker {
      until, reason, at
    }
    class Lock {
      owner PID, exclusive handle, gate file
    }
    class Log {
      timestamp, action, one rotated copy
    }
    class Handoff {
      project, timestamp, done, queued, next, closed suffix
    }
    class RunArtifacts {
      brief, prompt, worker logs, result, patch, worktree
    }
    Job --> ClaudeUsage : routing view
    Job --> CodexUsage : admission and retry
    Job --> LimitMarker : wait and retry
    Job --> Lock : registry admission
    Job --> RunArtifacts : output per job ID
    Log --> Job : dispatcher actions
    Handoff --> Job : human-readable references
```

`reason` describes the current outcome or wait. `routingReason` preserves why a tier was changed even when the runner records a wait or failure. `runnerPid` controls the board's liveness view; `codexPid` names the child process even for local jobs. The `dir` property the board uses is derived from the run folder and is not stored. Claude closes a note by changing its suffix to `.done.md`; that does not alter job state.

## Install and uninstall

```mermaid
flowchart TD
    Install[Install: check Git and Codex sign-in] --> Copy[Copy crew files; preserve config unless ResetConfig]
    Copy --> Setup[Prepare available local tags; update Claude rules and status line]
    Setup --> Opt{Heartbeat requested?}
    Opt -->|No| Done[Done]
    Opt -->|Yes| Snapshot[Save dispatcher environment]
    Snapshot --> OS{Operating system}
    OS -->|Windows| Win[Create or replace named Task Scheduler task]
    OS -->|macOS| Mac[Unload old user agent, write plist, then bootstrap]
    OS -->|Linux| Linux[Replace tagged entry in user crontab]
    Uninstall[Uninstall] --> Remove{Operating system}
    Remove -->|Windows| DelWin[Delete named task if present]
    Remove -->|macOS| DelMac[Boot out user agent and delete plist]
    Remove -->|Linux| DelLinux[Remove tagged crontab entries only]
    DelWin --> Restore[Remove Claude rules and crew status line]
    DelMac --> Restore
    DelLinux --> Restore
    Restore --> Files[Remove installed crew and history only with RemoveFiles]
```

Windows uses `schtasks /Create /SC MINUTE /MO 10 /TN codex-crew-heartbeat` with `/F` and a quoted PowerShell command that includes `-NoProfile -WindowStyle Hidden -File`. macOS uses `~/Library/LaunchAgents/com.codex-crew.heartbeat.plist` with `StartInterval` set to 600. Linux uses `*/10 * * * *` with the `# codex-crew-heartbeat` tag; the other crontab lines are preserved. The schedule belongs to the installing user. A scheduler cannot run ticks while the computer is off. The stock test suite checks command construction without installing real schedules.

## Reference tables

| Runner exit code | Meaning |
|---|---|
| `0` | Worker completed successfully. A patch may not exist if nothing changed. |
| `1` | Worker or setup failed; includes exhausted limit retries and uncaught script errors. |
| `2` | Timed out; runner attempted to stop the worker process tree. |
| `3` | Refused by admission limits, local availability/setup, or a hard-tier rule. |
| `4` | Invalid input, missing brief, invalid queued ID or stale queued request. |
| `5` | Codex is limited and the job was not queued. |
| `6` | Queued, still waiting, or requeued after a usage-limit failure. |

Only the runner uses this full exit-code table. The dispatcher exits `0` when another instance already owns its lock. The installer exits `1` for missing requirements or sign-in; terminating errors in the scripts are also nonzero.

| Configuration key | Default and purpose |
|---|---|
| `maxConcurrent` | `3`: hosted worker slots. |
| `maxLocalConcurrent` | `1`: Ollama worker slots. |
| `ollamaUrl` | `http://127.0.0.1:11434`: local endpoint unless `OLLAMA_HOST` is set. |
| `hardPerDay` | `5`: hard starts per local calendar day. |
| `maxTimeoutMin` | `45`: upper bound for a requested timeout. |
| `timeoutSeconds` | Unset: a positive value overrides the runner's timeout in minutes. |
| `maxBriefChars` | `40000`: maximum brief length in characters. |
| `maxLimitRetries` | `3`: maximum total attempts when Codex repeatedly reports a usage limit. |
| `dispatcherIdleExitMin` | `20`: minutes with no queued work before the dispatcher exits. |
| `dispatcherPollSeconds` | `30`: seconds between idle and normal queue checks. |
| `dispatcherLimitedPollSeconds` | `60`: seconds between queue checks while Codex is limited. |
| `dispatcherLogMaxKB` | `256`: size threshold for rotating the dispatcher and heartbeat logs. |
| `pruneAfterDays` | `14`: default age cutoff for finished runs when pruning. |
| `routing.claudeSaverAt` | `60`: Claude saver threshold for either window. |
| `routing.claudeCriticalAt` | `85`: Claude critical threshold for either window. |
| `routing.steeringReservePct` | `15`: policy reference; the code uses the critical threshold to implement the cutoff. |
| `routing.codexSaverAt` | `80`: Codex saver threshold for either window; saver blocks hard jobs. |
| `routing.codexStopAt` | `98`: stop new Codex work if either window reaches this level. |
| `routing.weeklyPaceMargin` | `10`: cushion in percentage points; defaults to 10 for older configurations. |
| `routing.localFirst` | `true`: prefer ready Ollama for bulk and standard; also the default in older configurations. |
| `routing.localFallback` | `true`: allow the same local mappings in Codex saver/out when local-first is disabled. |
| `local.maxEditFileKB` | `20`: route writes to Codex when an allowed file exceeds this size in KiB. |
| `guards.maxDeletePct` | `30`: warn when a write deletes more than this percentage of an existing text file's original lines. |
| `tiers` | Defines `local`, `local-plus`, `bulk`, `standard`, `review`, and `hard`. |
| `tiers.*.provider` | Omitted for Codex; `ollama` for the two local tiers. |
| `tiers.*.model` | Hosted model ID or tagged crew model passed to the CLI. |
| `tiers.*.effort` | Reasoning effort for that tier. |
| `tiers.*.timeoutMin` | Default job timeout if none is requested. |
| `tiers.*.baseModel` | Local only: installed Ollama model to wrap. |
| `tiers.*.contextTokens` | Local only: `32768` for both default local tiers; written as `num_ctx`. |

| File or path | Purpose |
|---|---|
| `install.ps1`, `uninstall.ps1` | Set up or remove the integration; leave Codex CLI installed. |
| `templates/claude-md-block.md` | Instructions copied into the user's `CLAUDE.md`. |
| `crew/crew.json` | Shipped defaults; installed copy is user-editable. |
| `crew/crew-lib.ps1` | Shared state, usage, routing, locking, model and process helpers. |
| `crew/crew.ps1` | The `crew` entry point forwards arguments and exit codes to the individual scripts. |
| `crew/crew-doctor.ps1` | `crew doctor` checks install and runtime state without changing it unless `-Fix` is passed. |
| `crew/crew-app.ps1`, `crew/app/` | `crew app` starts the Control Room server and opens its window; the folder holds the interface. |
| `crew/crew-projects-lib.ps1` | Project registry, health and alerts for the Control Room. |
| `crew/crew-review-lib.ps1` | Shared verdict writer, branch preflight, creation and guarded deletion. |
| `crew/crew-init.ps1` | `crew init` detects the project stack and writes a starter `.crew.json` at the git root. |
| `crew/codex-task.ps1` | `crew run`: admission, execution and artifact collection. |
| `crew/codex-dispatch.ps1` | Background queue polling and runner launch. |
| `crew/codex-jobs.ps1` | `crew jobs`, `crew show`, `crew clean` and `crew prune`. |
| `crew/crew-statusline.ps1` | Terminal usage capture and compact status. |
| `crew/crew-usage.ps1` | `crew status` and `crew usage`: pace, desktop readings and handoffs. |
| `crew/crew-heartbeat.ps1` | Quiet restart and stale-lock cleanup tick. |
| `crew/crew-heartbeat-schedule.ps1` | OS command construction and registration/removal. |
| `claude-usage.json` | Latest Claude reading and reset times. |
| `sessions/yyyy/MM/dd/rollout-*.jsonl` | Codex-owned log, read for its plan windows. |
| `codex-limited.json` | Local stop marker derived from a Codex limit failure. |
| `dispatcher-env.json`, `dispatcher-env.json.<pid>.tmp` | Launcher environment snapshot and its temporary atomic replacement. |
| `locks/registry.lock`, `locks/dispatcher.lock` | Owner PID plus an exclusive handle for admission and singleton dispatch. |
| `locks/*.lock.gate` | Stable short-lived open/unlink coordination handles; the dispatcher gate also records the lock holder PID for doctor. |
| `dispatcher.log`, `dispatcher.log.1` | Launch and queue activity plus the previous log. |
| `heartbeat.log`, `heartbeat.log.1` | Action-only heartbeat log plus the previous log. |
| `heartbeat.installed` | Registration receipt; uninstall only touches the OS schedule for an install that opted in. |
| `runs/<id>/job.json` | A job's input, route, attempts, state and output metadata. |
| `runs/<id>/brief.md`, `runs/<id>/prompt.md` | Caller brief and full worker prompt. |
| `runs/<id>/log.txt`, `runs/<id>/stderr.txt`, `runs/<id>/result.md` | Worker streams and final response. |
| `runs/<id>/changes.patch`, `runs/<id>/wt/` | Staged diff and private checkout for write jobs. |
| `runs/<id>/branch-wt/` | Temporary detached worktree for committing a reviewed patch; removed after creation or failure. |
| `runs/<id>/apply-journal/`, `runs/<id>/apply-undo/` | Legacy saved files: never opened, restored or pruned by the app. |
| `handoffs/*.md`, `handoffs/*.done.md` | Open and closed project notes. |
| `CLAUDE.md`, `settings.json`, `config.toml`, `*.bak-<timestamp>` | User rules, status line, optional Codex default model and before-change backups. |
| Temporary Modelfile | Generated for `ollama create`, then deleted. |
| Named task, LaunchAgent plist, or tagged crontab entry | Optional recurring heartbeat registration. |
| `tests/run.ps1`, `tests/run.sh`, `tests/tests.ps1`, `tests/codex-stub.js`, `tests/codex-stub.sh` | Isolated harnesses, checks and fake workers. |
| `README.md`, `CHANGELOG.md`, `docs/`, `tests/README.md` | User and maintainer documentation; not runtime inputs. |

## Why this design

- **Review branches:** Preflight checks the registered local repository and recorded base using a temporary index, exact preview SHA-256, fresh secret scan, path parser and bounded Git probes. Redacted or truncated previews cannot authorize creation. Five-minute, random, single-use confirmations bind the action, project, job, patch, base, branch and recorded branch state. Under common Git repository and registry locks, the app creates a detached private worktree without checkout, checks out the base with private Git directory and worktree explicitly set and its configured filters disabled, applies the exact patch to its index, and commits using configured identity and signing. It verifies the parent and tree against a temporary-index application, removes the worktree and atomically creates the branch ref only if absent. Deletion checks worktree usage and the recorded commit using a conditional ref delete. The user checkout, index and HEAD are never written. Git hooks, fsmonitor, prompts and configured filters are disabled; unsafe paths, symlinks, gitlinks, submodules, binary formats, attribute changes and unsupported filter/encoding attributes are refused. Limits are 300 patch paths, 5 MiB patch bytes, 200,000 preview characters, 64 MiB content, 10,000 base and patch paths, and 20 seconds of review work plus bounded cleanup. Legacy saved folders are left untouched and block branch creation; prune skips them under the registry lock. Workers save literal UTF-8 patch names with `core.quotePath=false`; the parser also accepts Git octal-quoted UTF-8 names. New jobs record `sourceBranch` separately from the private checkout branch.
- **File locks:** An exclusive handle gives local callers a shared admission boundary without a database or daemon and is released if the owner exits. The PID is for cleanup, not for acquiring the lock. The cleanup gate prevents the heartbeat from unlinking a lock while a runner opens it, which matters on systems that let a process unlink an open file. A reused PID may delay cleanup but does not hold the handle. Use local storage, not a shared network queue.
- **WMI on Windows:** `Win32_Process.Create` detaches the dispatcher from the original terminal with the real PowerShell executable. A plain child launch may remain tied to that caller. Unix uses `setsid` or `nohup` with detached streams. The saved environment keeps a scheduler's smaller `PATH` from replacing the user's worker configuration.
- **Fixed-context crew models:** A separate Ollama tag pins `num_ctx` without changing the base tag for other tools. It avoids unexpectedly small context but uses more local memory. Separate slots prevent a heavy local queue from occupying hosted worker capacity.
- **Local-first:** Routine work preserves hosted usage. Local throughput and quality vary, so Claude reviews every diff and can rerun the same brief with `-NoLocal` rather than taking over large edits.
- **Pacing:** An absolute cutoff can miss early overspending. A linear budget and a small cushion respond sooner, then relax as time catches up. This is a steering signal, not a prediction of how many jobs remain.
