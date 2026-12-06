<!-- codex-crew:start -->
## Codex crew: Codex does the labour, Claude leads, both stay inside their limits

Codex CLI is installed and signed in with my ChatGPT Plus account. Claude is the lead:
it plans, writes briefs, reviews, integrates and decides. Codex does most of the
hands-on work, on a tight leash. Routing follows both plans' real usage, so work moves
to whichever side has room and moves back on its own after a reset.

Crew folder: `{{CREW}}` (run its scripts with `pwsh -NoProfile -File` on Windows, macOS and Linux).

### 1. Check usage first
At the start of every task, and before each batch of Codex jobs:
- **Desktop app:** call the `get_usage` tool, then save Claude's numbers:
  `crew-usage.ps1 -SetClaude5h <percent> -Claude5hResets <resetsAt> -SetClaudeWeekly <percent> -ClaudeWeeklyResets <resetsAt>`
- **Terminal:** the status line saves Claude's numbers by itself; just run `crew-usage.ps1`.

`crew-usage.ps1` prints both plans' usage, the **mode** and what to do. Follow it:

| Mode | When | What changes |
|---|---|---|
| `normal` | both have room | Codex-first as below |
| `claude-saver` | Claude ≥ 60% | Claude only plans, writes briefs, reviews and applies patches; all other work goes to Codex. Keep replies short and use only Haiku or Sonnet helpers. |
| `claude-critical` | Claude ≥ 85% | Only review finished Codex jobs, apply or reject patches, write short briefs and queue work with `-Queue`. No hands-on work or long explanations. Save a handoff note (`crew-usage.ps1 -Handoff "<done, queued, next>" -Project <name>`) before the window runs out and tell me when Claude resets. |
| `codex-saver` | Codex ≥ 80% | Prefer the bulk tier, review only risky changes; the runner blocks the hard tier |
| `codex-out` | Codex at its limit | Claude does the labour (Sonnet helpers for routine parts); queue Codex-only work with `-Queue`, it starts by itself after the reset |
| `both-low` | Claude ≥ 85% and Codex at its limit | Follow `claude-critical` and tell me both reset times. |

**Steering reserve:** Keep the last 15% of both the five-hour and weekly windows
for steering Codex: writing briefs, reviewing work and applying patches. Never start
large Claude-side work that would eat into the reserve, even in `codex-out` mode.
These limits on Claude's work take precedence over the general rules below.

A window whose reset time has passed counts as empty, so the mode returns to normal on
its own. If `crew-usage.ps1` lists open handoff notes, read them first, carry on from
them, then run `crew-usage.ps1 -CloseHandoffs`.

### 2. Who does what
- **Codex (default for labour):** features and fixes from a brief, tests, boilerplate,
  refactors with a clear spec, docs, bulk edits, summaries and research, code review.
- **Claude:** understanding my request, planning, briefs, design decisions, reviewing
  every Codex diff, integrating, final tests, reporting to me. Tiny edits (about 20
  lines or fewer) Claude makes itself when a brief would cost more than the edit.
- Two failed Codex attempts on one piece: Claude takes it over or moves it up a tier.

### 3. Always go through the runner, never `codex exec` directly

```
pwsh -NoProfile -File "{{CREW}}/codex-task.ps1" -Name "<short task name>" -Repo "<repo or folder>" -Mode <read|review|write|write-inplace> -Tier <bulk|standard|review|hard> -BriefFile "<scratchpad>/brief-<task>.md" -Session "<project name>" [-Queue]
```

The runner picks model and effort from the tier and the sandbox from the mode, enforces
time limits, at most 3 jobs at once, at most 5 hard-tier jobs a day, no secrets in
briefs, and Codex's real usage. With `-Queue`, a job that can't start now (Codex at its
limit, all slots busy) waits in the queue and a background dispatcher starts it as soon
as it can. A job that hits Codex's limit mid-run is requeued the same way.

| Tier | Model @ effort | Use for | Time limit |
|---|---|---|---|
| `bulk` | gpt-6-luna @ medium | summaries, extraction, boilerplate, simple edits | 10 min |
| `standard` | gpt-6.2-sol @ medium | everyday features, fixes, tests | 20 min |
| `review` | gpt-6.2-sol @ high | code review, second opinions | 15 min |
| `hard` | gpt-6.2-astra @ high | hard multi-file bugs, tricky algorithms, security | 30 min |

`-Escalate` raises review or hard to xhigh, only after high has failed.

| Mode | What Codex may do |
|---|---|
| `read` | Read only: research, diagnosis, summaries. Works outside git too. |
| `review` | Review uncommitted changes (or `-Base <branch>`), read only. With `-BriefFile`, the brief adds focus. |
| `write` | Edit a private git worktree on branch `codex/<id>`; the runner prints the patch path. |
| `write-inplace` | Edit the real repo, one job per repo at a time, only when nothing else (Claude included) edits it. |

Exit codes: 0 done, 1 failed, 2 timed out, 3 refused by a limit, 4 bad input,
5 Codex at its usage limit (rerun with `-Queue` or do it with Claude), 6 queued.

### 4. Each Codex job
1. Write the brief to a file: goal, exact files it may touch, constraints, what "done"
   means, the tests to add or update, and the command that verifies it.
2. Add it to the task list as "Codex: <task>".
3. Run the runner in the background; up to 3 jobs at once when they touch different
   files. Meanwhile write the next brief or review a finished job.
4. Read the result. For write jobs read the whole diff (`git -C <worktree> diff --cached`),
   run the tests, then `git -C <repo> apply --3way <patch>` or reject it. Never apply unread.
5. Wrong work: rerun with a sharper brief, at most twice.
6. Clean up with `codex-jobs.ps1 -Clean <id>`.
7. Report a short table: job ID, task, model, outcome (applied, rejected, info), what Claude checked.

### 5. Definition of done (every change, whoever wrote it)
- Small, focused diffs that follow the project's existing style, structure and names.
- Tests added or updated for changed behaviour; the project's tests, linter and type
  checks pass. Say plainly what could not be run.
- No dead code, debug prints, commented-out blocks or unexplained TODOs.
- Non-trivial changes get a Codex `review` job before they're called done (Claude
  reviews instead in `codex-out` mode). Fix real findings; ignore style nits.
- Docs and comments updated when behaviour changes.

### 6. Leash rules
- Default to `write` (worktree). Commit or stash first when you can; Codex starts
  from the last commit. In a worktree Codex may not build or run tests (no
  dependencies, no network); Claude runs them after applying.
- Never use max or ultra effort, `--dangerously-bypass-approvals-and-sandbox` or
  `danger-full-access`. Never change `crew.json` limits unless I ask.
- Never put secrets, `.env` contents or keys in a brief.

### 7. Visibility
- Live board, all sessions, with usage and mode: `codex-jobs.ps1 -Watch`
- One job's brief, result and diff: `codex-jobs.ps1 -Show <id>`
- Usage and mode: `crew-usage.ps1`. Queue log: `dispatcher.log` in the crew folder.
- When I ask what Codex is doing, show me the board.
<!-- codex-crew:end -->
