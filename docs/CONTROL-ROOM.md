# Control Room design

The Control Room is the crew's telemetry app. This document records what was wrong with the first version, the decisions behind the new one, the contract between its server and interface, and what comes next.

## What was wrong

| Problem | Evidence in the first version |
| --- | --- |
| It is one long page, not an app | Five anchor links scroll through one document. Opening a job sends you to a side column far from the row you clicked. Nothing has its own address. |
| Projects are invisible | Job rows never say which repository they belong to, and analytics pool every project's numbers together. |
| It speaks in internals | "refused", "local-plus", "codex-saver", `41625633 ms`. |
| It shows data, not answers | A refused job and a finished one carry the same weight. Nothing says what needs you or what to do next. |
| It is misleading in places | `api.anthropic.com` is drawn as failing because an unauthenticated probe gets HTTP 404, although the host is reachable. |
| It is hard to return to | You need a terminal command, and it opens as one more browser tab. |

## Decisions

**Delivery: a local app window.** The PowerShell server on 127.0.0.1 stays, so data never leaves the computer and there is nothing new to install. `crew app` starts the server in the background if needed and opens the Control Room in its own window (Edge or Chrome app mode, else the default browser). On Windows the installer adds a Start menu shortcut. Electron and Tauri were rejected: they add a build chain and updates for no extra ability. A hosted web app was rejected because the data is private.

**No build step.** The interface is plain ES modules, CSS and HTML in `crew/app/`, served as files under a strict content security policy. There are no dependencies.

**One app, two depths.** Simple and Advanced are the same places at different depth, never two products. Switching keeps the page, project, filters and open task.

| | Simple (default) | Advanced |
| --- | --- | --- |
| Language | Task, worker, "Couldn't start" | The same, plus tier, model, mode, IDs |
| Home | One-sentence status, live Crew board, what needs you, project cards | Adds chip IDs and tiers, key numbers, throughput chart, project table |
| Tasks | Live Crew board, shared range, status tabs, model and effort badges, and Worker, Model and Effort filters | Adds chip IDs and tiers, sortable columns, ID copy and Tier, Category and Session filters |
| Running now | Every running task grouped by project, with project and model filters, per-project counts and fold-away lists | The same, with effort in the model badge |
| Task | The story: asked, happened, what to do next | Adds timeline, patch, logs, raw record |
| Insights | Three plain findings with one chart each | Every chart, slow-job causes, model scorecard |
| Extra places | None | Event log |

**Project scope is a place, not a filter.** Every address starts with a scope: `#/all/tasks` or `#/p/<project>/tasks`. The switcher at the top of the sidebar always shows the scope, and the active project's colour becomes the app's accent, so being inside a project looks different from looking at all of them. Switching project keeps the current section and mode. In the all-projects scope every task, alert and event carries its project's name and colour. Metrics that belong to the computer (CPU, network, plan usage) are labelled "Shared by all projects".

**Projects organise themselves.** A project is a repository, not a folder:

1. Folders with the same `origin` remote are one project with several locations (clones and worktrees). Remote identity ignores credentials and letter case, but preserves nondefault ports.
2. Otherwise the folder is the project. Two folders that share a name stay separate and show their parent folder.
3. A job keeps the project recorded at creation or first assignment, even if another repository later uses its path. For older jobs with no stored identity, use the current origin if the folder exists. If it is gone, use an unambiguous recorded location or an exact and unique folder-name and session match; otherwise keep it separate. Only the current owner of a reused path shows it as existing.

Name, purpose, owner, technology and colour get defaults from the repository. You can override them in the app (`projects.json` in the crew folder), and a repository can ship shared defaults in the `project` block of its `.crew.json`. App overrides win.

**Health is derived, with a reason.** `problem`: an open critical alert, or at least half of the last five finished tasks failed. `attention`: any open warning. `healthy`: otherwise. `unknown`: no task in 30 days. Health always comes with one sentence that explains it.

**Alerts are conditions, not messages.** They are recomputed from current data, so they clear themselves. Each belongs to one project or to the computer, says what happened in plain words, and gives a next step. Dismissing hides an alert until it happens again.

**Who did what is visible.** The Tasks page starts with the crew: one card each for Claude, Codex and Local AI with tasks, working time, tokens and how often the work was accepted first time. Claude's tokens are not recorded anywhere, so its card shows reviews and allowance instead of inventing a number.

**You decide, the app carries it out.** The app can record a verdict and, after explicit confirmation, commit a finished patch to a new branch on its recorded base. It never touches your working folder, index or HEAD, and never pushes, merges, runs jobs or changes crew settings.

**One refresh for all telemetry.** Insights, System, Event log and Running now each have a **Refresh all** button. It reads `/api/state`, `/api/analytics` and `/api/events` once, at the same time, with GET requests only, so running tasks are untouched. A section whose request fails keeps its last data and is marked **Stale** with the time of that data. The last time every section updated is shown next to the button.

**Running now** is read-only. It lists tasks whose status is `starting` or `running` from `/api/state`, grouped by project. A task with no project, or a project the app does not know, appears under **No project assigned**. Projects with nothing running show **No active tasks** until a filter is set. Filters are the `project` and `model` address parameters. A finished task leaves the list the next time state arrives.

## Addresses

`#/<scope>/<section>[?task=<id>&…]`, where scope is `all` or `p/<projectId>`, and section is one of `home`, `running`, `tasks`, `alerts`, `insights`, `projects`, `system`, `events` (Advanced). `?task=` opens the task panel over any section. Filters live in the query too, so Back, reload and sharing a link on this computer all work.

## Server contract

All responses are JSON with `Cache-Control: no-store`. Timestamps named `*Ts` or `ts` are Unix milliseconds. Every field may be null unless noted. Requests need a loopback client and an allowed Host header.

### `GET /api/state[?job=<id>]`

Everything the first version returned, with these changes: `jobs` holds up to 200 newest jobs; each job also has `projectId` (never null), `category`, `verdict` (`{result, reason, testsPassed, ts}`), `queuedAt`, `exitCode`, `branch`, `startTs`, `endTs`, `queuedTs`, `linesAdded`, `linesRemoved`. Job states are `queued`, `starting`, `running`, `done`, `cancelled`, `refused`, `failed`, `timeout` and `lost`. A live runner in `starting` is reported as Starting, not Running. Cancelled appears under Finished, but does not raise alerts or count as a failed or successful run. New top-level fields:

```
version            "0.3.0"
build              12-character hash of the server's scripts and app files, computed at startup
computer           latest system snapshot: {ts, cpuPct, ramUsedMB, ramTotalMB, gpuUtilPct, vramUsedMB, vramTotalMB, gpuTempC, diskFreeGB, onAC, batteryPct}
limits             {maxConcurrent, maxLocalConcurrent, hardPerDay, hardToday, claudeSaverAt, claudeCriticalAt, codexSaverAt, codexStopAt}
typicalMs          {"<tier>": median duration of done jobs, ...}
crew               [{provider, slots, running: [jobId], starting: [jobId], queued: [jobId]}]
projects           [Project]   alerts   [Alert]
```

The board uses live runner IDs and the dispatcher's oldest-first order for each provider. Active and queued jobs take precedence in the 200-job window; the rest are ordered by latest completion or activity. Active jobs include `phase` and `phaseStartedTs` from recent phase telemetry; if unavailable, the phase falls back to `worker_run` and the step timestamp is null. Queued jobs include `queuePosition` (one-based per provider), `waitingFor` (`slot`, `codex-reset`, `local-ai`, `repository`, or `other`), and `expectedStartTs` (epoch milliseconds or null). A slot estimate uses observed tier medians and at least a minute for occupied slots; it is not a promise of dispatch.

`Project`:

```
id, name, description, owner, environment, priority, color, pinned, archived   effective values
defaults     {name, description, owner, environment, priority, color}         values used when not overridden
overridden   ["name", ...]
stack        ["Node.js", "TypeScript", ...]
remote       "github.com/AbfCodes/sortpilot" (no credentials, ever)
locations    [{path, exists}]
dependsOn    [projectId]      usedBy  [projectId]
health       "healthy" | "attention" | "problem" | "unknown"     healthReason  "one sentence"
activity     "running" | "active" (7 days) | "quiet" (30 days) | "dormant"
lastActivityTs
stats        last 7 days: {tasks, done, failed, refused, running, queued, needsReview, accepted, acceptedWithFixes, rejected, tokens, medianMs, daily: [{day: "2026-12-13", done, failed, other} x7, oldest first]}
openAlerts   {critical, warning, info}
```

`environment` is `development` (default), `staging`, `production` or `none`. `priority` is `high`, `normal` (default) or `low`. `color` is one of `blue orange aqua yellow magenta green violet red`.

`Alert`:

```
id          stable for the same occurrence
projectId   null means the computer, shared by all projects
severity    "critical" | "warning" | "info"
kind        "task-failed" | "tasks-refused" | "review-waiting" | "guard" | "queue-stuck" | "dependency" | "usage" | "worker" | "computer" | "network" | "collector"
title       plain sentence     detail  one or two plain sentences     technical  raw reason for Advanced
action      {label, command}   command may be null
jobIds      [id]     count     sinceTs    dismissed  true | false
```

### `GET /api/job?id=<id>`

`{job, brief, result, patch, patchHash, patchPath, patchTruncated, savedFiles, log, errors, analysis, slowCauses}`. `job` is the projected job. Credential values are masked before text is capped: brief and result 20,000 characters, patch 200,000, `log` and `errors` the last 20,000, excluding a partial first line. `patchHash` is the SHA-256 of the exact complete UTF-8 preview bytes, or null when the patch is truncated, redacted or invalid. Such a patch cannot authorize branch creation. `savedFiles` lists notices for legacy saved folders. `analysis` is the result of `Get-CrewJobAnalysis` without `job`. 404 for an unknown ID, 400 for a malformed one.

### `GET /api/analytics?since=<n>h|<n>d[&project=<id>]`

The existing shape plus `project`, and `daily: [{day, projectId, done, failed, refused, other, tokens}]`. With `project`, every job-based field covers only that project. `system`, `network` and `bandwidth` always describe the computer. Network samples have `reachable`: true when any HTTP response below 500 arrived, whatever `ok` says.

### `GET /api/events?since=<n>h|<n>d[&project=<id>][&job=<id>][&limit=<1-1000>]`

`{events: [{ts, jobId, projectId, jobName, type, ...original fields}], total, truncated}`, newest first, default limit 300.

### `POST /api/projects/<id>`

Body: any of `name`, `description`, `owner`, `environment`, `priority`, `color`, `pinned`, `archived`, `dependsOn`. `null` removes an override. Returns the updated `Project`. Text is trimmed, without control characters: name 60, owner 60, description 300 characters. A project cannot depend on itself or on an unknown project.

### `POST /api/alerts/dismiss`

Body: `{id, dismissed: true|false}`. Returns `{ok: true}`. State clears a dismissal after a successful reading shows its condition is gone, so a recurrence is visible again. Unavailable readings do not clear dismissals.

Both POST routes need `Content-Type: application/json`, an `X-Crew-App: 1` header, an `Origin` equal to the server's own, and a body of at most 16 KiB; otherwise 400, 403, 413 or 415. Other paths answer 405 to POST.

### Files

`/` serves `app/index.html`; `/app/<file>` serves files from the fixed list in `crew/app/` by exact name. Policy: `default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`.

### Live plan usage

Readings come from the tools themselves and cost no allowance: `codex app-server` (`account/rateLimits/read`) and `claude -p "/usage"`. One short background process reads both, never the request loop. It runs every 3 minutes while the app is open, every minute while it is open and a task is running, when a job ends, on the heartbeat, and when you press refresh. At most one runs at a time. A failed reading never replaces a good one; the older sources (Codex session logs, the status line, `crew usage -SetClaude5h`) stay as fallback and the newest reading wins.

`usage.<plan>` in `/api/state` gains `asOfTs`, `source` (`live`, `log`, `status-line`, `manual`), `stale` (older than 15 minutes) and `error` (why the last live reading failed, in plain words). `usageRefreshing` is true while a reading runs. `POST /api/usage/refresh` with `{}` starts one and returns `{started: true|false}`.

### Crew figures in `GET /api/analytics`

`members: [{provider, model, tier, tasks, running, starting, queued, done, failed, refused, cancelled, tokens, workMs, medianMs, filesChanged, accepted, acceptedWithFixes, rejected}]`, one row for each provider, model and tier in the range, following `project`. `failed` includes timeout and lost, not cancellation; analytics day buckets also track `cancelled` separately. `workMs` is the sum of run time without queue time. `reviews: {total, accepted, acceptedWithFixes, rejected}` counts verdicts given in the range.

Tasks uses one range for the list and crew figures: Today (rounded to whole elapsed hours), 7 days by default, 30 days, or All time. Running, starting and queued tasks are always included. All time lists every task available from `/api/state`; crew figures are explicitly limited to the last 90 days.

### `POST /api/jobs/<id>/verdict`

Body: `{result, reason, testsPassed}`. Same rules and effect as `crew verdict`. Returns `{job}`.

### `GET /api/jobs/<id>/apply?patchHash=<preview-hash>`

Branch creation is off until `"controlRoom": { "applyPatches": true }` is set in crew.json; while off, both routes answer 403 and jobs report `hasPatch: false`.

Checks whether a finished patch can be committed to a new branch on its recorded base. The server checks against a temporary index, never the user's index or working folder. A confirmation requires the hash of the exact, complete UTF-8 preview. Changed hashes require a fresh review. A truncated preview says "Too large to review here; apply it yourself after reading it". If redaction changes any patch text, the server refuses: "This patch contains text that is hidden for safety; review and apply it yourself."

```
{state: "ready" | "branched" | "blocked", patchHash, repo, branch, baseCommit, currentBranch, sourceBranch, commit?,
 files: [{path, oldPath, added, removed}], blockers: [{code, message}], warnings: [{code, message}], canDelete, confirmation}
```

Blockers: `not-finished`, `not-a-patch`, `secret`, `redacted`, `repo-missing`, `repo-changed`, `base-missing`, `branch-exists`, `busy`, `preview-changed`, `too-large`, `does-not-fit`, `saved-files`. Warnings: `out-of-scope`, `encoding`, `large-deletes`, `not-reviewed`, `other-branch`, `rejected`, `branch-in-use`, `saved-files`. A branch is `branched` only while it points at the commit recorded for the task and patch. A checked-out branch cannot be deleted by the app.

The repository must be a fully qualified local path registered against the exact job and project key before any repository probe. Network and device paths, unsafe patch paths, symlinks, submodules, gitlinks, binary patches, Git attribute changes, filter attributes and unsupported encoding conversions are refused. Git uses argument lists, no prompts, bounded timeouts, disabled hooks and fsmonitor, and disabled configured filter drivers. Checks use a maximum of 300 patch paths, 5 MiB patch bytes, a 200,000-character preview, 64 MiB content budget including the private checkout, at most 10,000 base and patch paths, and 20 seconds of review work plus a bounded cleanup allowance.

### `POST /api/jobs/<id>/apply`

Body: `{patchHash, action: "branch" | "delete-branch"}`. Header: `X-Crew-Review: <confirmation>` from the successful check for that action. The single-use confirmation expires after five minutes, binds the repository, job, patch hash, base, branch and recorded branch state, and is invalidated by a later repository action. The server repeats its checks under repository and registry locks.

Creation registers `runs/<id>/branch-wt` detached without checkout, then checks out the base in that private worktree with the filter options resolved for its Git directory, applies the exact patch bytes with `git apply --index --whitespace=nowarn` (no three-way merge), and commits as `<task name> (crew <id>)` with the configured Git identity and signing settings. The committed parent and tree must match the base and a cached application of the reviewed bytes. The private worktree is removed even on failure. A signing failure refuses creation. The app creates `refs/heads/crew/<slug>-<last 4 of id>` atomically only if absent, then records `branched: {ts, branch, commit, patchHash}` and emits `job.branched` with IDs and file count only. No changes are pushed or merged. Delete checks that the branch is not checked out in any worktree and conditionally deletes it only at the recorded commit; success records `branchDeleted` and emits `job.branch-deleted`. The user's working folder, index and HEAD are not touched.

Runs with an earlier `apply-journal` or `apply-undo` are never pruned or used to create branches. The panel reports "An earlier version left saved files in <path>; nothing will be done with them." The app never reads or restores their contents.

## Phases

| Phase | What | State |
| --- | --- | --- |
| 1 | Project model, alerts, app shell, Simple and Advanced, scoped views, task panel, `crew app` and Start menu shortcut | Done |
| 2 | Crew figures on the Tasks page, verdicts and branch creation from the task panel, live plan usage, desktop notifications for critical alerts, saved views | In progress |
| 3 | Read from the planned SQLite event log, so history scales beyond run folders; task replay and search | After v0.4 |
| Postponed | Custom dashboards, team sharing, remote workers, automatic dependency detection | Only if people ask |

Custom dashboards are postponed on purpose. Good defaults per project remove the main reason to build one, and every custom dashboard is something its owner must maintain.
