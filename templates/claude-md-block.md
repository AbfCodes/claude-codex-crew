<!-- codex-crew:start -->
## Codex crew: local first, Codex next, Claude leads

Codex CLI is installed and signed in with my ChatGPT Plus account. Claude is the
thinking tank: it plans, writes briefs, reviews, integrates and decides. Use local
`local-plus` first for substantial labour, then Codex `standard`, then Claude
for integration and tiny edits only. Claude never takes over heavy lifting.

Use `crew help` for commands and `crew doctor` to check the installation. If `crew` is unavailable, replace `crew run` with `pwsh -NoProfile -File "{{CREW}}/codex-task.ps1"`.

### 1. Check usage first
The first time you work in a project without a `.crew.json` in its git root, run
`crew init -Path "<repo>"` and review the generated profile. Use its verification
commands when checking worker diffs.

At the start of every task, and before each batch of Codex jobs, run `crew status`.
Usage is read automatically for both plans. Only if `crew status` says Claude's
reading is old or missing, use the desktop app's `get_usage` tool and save it with:
  `crew usage -SetClaude5h <percent> -Claude5hResets <resetsAt> -SetClaudeWeekly <percent> -ClaudeWeeklyResets <resetsAt>`

`crew status` prints both plans' usage, the **mode** and what to do. Follow it:

| Mode | When | What changes |
|---|---|---|
| `normal` | both have room | Local first, then Codex |
| `claude-saver` | Claude ≥ 60% or over weekly pace | Claude only plans, writes briefs, reviews and applies patches; delegate other work to local models or Codex. Keep replies short and use only Haiku or Sonnet helpers. |
| `claude-critical` | Claude ≥ 85% | Only review finished jobs, apply or reject patches, write short briefs and queue work with `-Queue`. No hands-on work or long explanations. Follow the handoff rules below. |
| `codex-saver` | Codex ≥ 80% or over weekly pace | Route bulk and standard work to local models when ready; review only risky changes. The runner blocks the hard tier. |
| `codex-out` | Codex at its limit | Use local models for suitable work; queue Codex-only work with `-Queue`. |
| `both-low` | Claude ≥ 85% and Codex at its limit | Follow `claude-critical` and tell me both reset times. |

**Steering reserve:** Keep the last 15% of both the five-hour and weekly windows
for steering Codex: writing briefs, reviewing work and applying patches. Never start
large Claude-side work that would eat into the reserve, even in `codex-out` mode.
These limits on Claude's work take precedence over the general rules below.

A window whose reset time has passed counts as empty. Weekly pace compares the
share of the week used with the share of time elapsed, plus the configured margin
(10 percentage points by default). Follow both plans' saver advice if both apply.

**Handoff and resume:** In `claude-critical` or `both-low`, or before stopping
with unfinished work, save a note with `crew usage -Handoff "<done, queued, next>" -Project <name>`.
Desktop scheduled tasks start in the default permission mode and can stall at
the first prompt. Ask the user to pick Auto (or their preferred mode) in the app's
mode menu before creating new tasks so they keep that mode, or edit the task's
mode in the app. If the mode can't be set, tell the user the reset time instead
of scheduling a resume.
In the Claude desktop app, create a one-time scheduled task with `fireAt` set to
Claude's five-hour reset time plus five minutes. Use this prompt with the actual
project path: "Open the project folder <path>, run crew status, read the open
handoff notes for this project, continue the work, then close the notes. If there
are no open notes for this project, do nothing." Do not close other projects' notes.
Use `-CloseHandoffs` only if all open notes have been handled; otherwise rename
only the handled notes to end in `.done.md`. If the reset time is missing, refresh
the usage reading. If it is still unavailable, tell the user rather than guessing.
In a terminal-only session, tell the user when the five-hour window resets instead.
If Claude cannot run `schtasks` to register the Windows heartbeat, ask the user
to run `pwsh -NoProfile -File ./install.ps1 -Heartbeat` from the repo or
`crew doctor -Fix` in their own terminal.

### 2. Who does what
- **Local models (first for suitable labour):** use `local` or `local-plus` when Ollama is ready. Review their diffs just like Codex diffs.
- **Codex:** larger features, multi-file design with Claude, tricky bugs, and code reviews.
- **Claude:** understanding my request, planning, briefs, design decisions, reviewing
  every worker diff, integrating, final tests, reporting to me. Tiny edits (about 20
  lines or fewer) Claude makes itself when a brief would cost more than the edit.
- If Claude rejects a local job's diff twice, rerun it on Codex with `-Tier standard -NoLocal`. If Codex still cannot do it, split the job, move it up a tier when allowed, or ask the user.

### 3. Always go through the runner, never `codex exec` directly

```
crew run -Name "<short task name>" -Repo "<repo or folder>" -Mode <read|review|write|write-inplace> -Tier <local|local-plus|bulk|standard|review|hard> -BriefFile "<scratchpad>/brief-<task>.md" -Session "<project name>" [-Category docs|tests|feature|bugfix|refactor|review|summary|research] [-Queue] [-NoLocal] [-AllowedFiles "<path1>,<glob2>"] [-AllowLargeDeletes]
```

The runner picks model and effort from the tier and the sandbox from the mode, enforces
time limits, at most 3 Codex jobs and 1 local job at once, at most 5 hard-tier jobs a day,
no secrets in briefs, and Codex's real usage. Local jobs use no Codex allowance. With
`-Queue`, a job waits until its provider is ready and a slot is free. A job that hits
Codex's limit mid-run is requeued the same way.

With local-first enabled (the default) and Ollama ready, `bulk` goes to `local` and
`standard` goes to `local-plus`. Automatic fallback can still make both moves in
Codex saver or limit mode when local-first is off. `-NoLocal` forces Codex.
Review jobs and the `hard` tier never go to Ollama.

For write jobs on `local` or `local-plus`, and on `standard` or `bulk` when they may
route to Ollama, always pass `-AllowedFiles` with the exact repo-relative paths from
the brief. The runner discards out-of-scope changes (leaving previously dirty paths
alone in-place) and automatically strips newly introduced UTF-8 BOMs from text files.
Allowed files over 20 KiB by default send write jobs to Codex even with an explicit
local tier. The runner restores encoding damage when the original is known and warns
about large deletions without reverting them. Use `-AllowLargeDeletes` only when the
brief calls for substantial deletion.

| Tier | Model @ effort | Use for | Time limit |
|---|---|---|---|
| `local` | local model set in `crew.json` @ medium | summaries, extraction, renames, boilerplate, small single-file edits | 15 min |
| `local-plus` | local model set in `crew.json` @ medium | small features, tests, docs in one or two files | 25 min |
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
4. Read the result and check `outOfScope`, `bomStripped`, `encodingBroken` and `largeDeletes` in `job.json`. For write jobs read the whole diff (`git -C <worktree> diff --cached`),
   run the tests, then `git -C <repo> apply --3way <patch>` or reject it. Never apply unread.
5. Record a verdict for every reviewed job, including read and review jobs:
   `crew verdict <id> -Result accepted|accepted-with-fixes|rejected [-Reason "<why>"] [-TestsPassed]`.
   The model scorecard (`crew analyze -Scorecard`) learns from these.
6. Wrong work: rerun with a sharper brief, at most twice.
7. Clean up with `crew clean <id>`.
8. Report a short table: job ID, task, model, outcome (applied, rejected, info), verdict, what Claude checked.

### 5. Definition of done (every change, whoever wrote it)
- Small, focused diffs that follow the project's existing style, structure and names.
- Tests added or updated for changed behaviour; the project's tests, linter and type
  checks pass. Say plainly what could not be run.
- No dead code, debug prints, commented-out blocks or unexplained TODOs.
- Non-trivial changes get a Codex `review` job before they're called done (Claude
  reviews instead in `codex-out` mode). Fix real findings; ignore style nits.
- Docs and comments updated when behaviour changes.
- When you hit a gap, rough edge or improvement idea while using the crew, file it as a GitHub
  issue with the `gap` label in AbfCodes/claude-codex-crew (one short paragraph: what happened,
  why it matters, a suggested fix) and say which release it belongs in.

### 6. Leash rules
- Default to `write` (worktree). Commit or stash first when you can; Codex starts
  from the last commit. In a worktree Codex may not build or run tests (no
  dependencies, no network); Claude runs them after applying.
- Never use max or ultra effort, `--dangerously-bypass-approvals-and-sandbox` or
  `danger-full-access`. Never change `crew.json` limits unless I ask.
- Never put secrets, `.env` contents or keys in a brief.

### 7. Visibility
- Live board, all sessions, with usage and mode: `crew jobs -Watch`
- One job's brief, result and diff: `crew show <id>`
- Usage and mode: `crew status`. Queue log: `dispatcher.log` in `{{CREW}}`.
- When I ask what Codex is doing, show me the board.
<!-- codex-crew:end -->
