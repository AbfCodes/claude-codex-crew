# Start here

This toolkit lets you ask Claude Code for work and have Codex do most of it. It runs on Windows, macOS and Linux. Think of it like a building site:

| Part | What it does |
|---|---|
| Claude, the site foreman | Plans the work, writes job instructions, and checks the results before accepting changes. |
| Codex, the crew | Does the hands-on work, such as fixing a bug or writing tests. |
| Runner, the gatekeeper | Checks each job against the rules before letting it start. It limits what the job can do and how long it can run. |
| Jobs board, the whiteboard | Shows what is running, waiting, or finished. |

## What you need

| What | Where to get it |
|---|---|
| A local Claude Code session | Use the CLI, an IDE extension, or the desktop app's Code tab where available. |
| Claude Pro or higher | See [Claude plans](https://claude.com/pricing). |
| ChatGPT Plus or higher | See [ChatGPT plans](https://chatgpt.com/pricing/). Use this account to sign in to Codex. |
| PowerShell 7.5 or newer, Git and Codex CLI | Follow the steps for your system below. Node.js and npm are only needed for the npm version of Codex. |

### Windows

Run `winget install Microsoft.PowerShell`, `winget install Git.Git` and `winget install OpenJS.NodeJS.LTS`. Open a new terminal and run `npm.cmd install -g @openai/codex`.

### macOS

With Homebrew, install PowerShell (`brew install --cask powershell`, or `brew install powershell` if the cask is unavailable) and Git (`brew install git`). Install native Codex with `brew install codex`, or install Node.js with `brew install node` and then run `npm install -g @openai/codex`.

### Linux (Ubuntu or Debian)

Enable [Microsoft's package repository for your distribution](https://learn.microsoft.com/powershell/scripting/install/install-powershell-on-linux), then run `sudo apt update` and `sudo apt install powershell`. Alternatively, if you use snap, run `sudo snap install powershell --classic`. Install Git, Node.js and npm with `sudo apt install git nodejs npm`, then run `npm install -g @openai/codex`.

## Set up the crew

1. On any of the three systems, start `pwsh` and check the tools:

   ```powershell
   pwsh --version
   git --version
   codex --version
   ```

   Each line prints a version number. PowerShell must be 7.5 or newer. If a command is missing, check that you installed its tool and reopen PowerShell.

2. Sign in to Codex:

   ```powershell
   codex login
   codex login status
   ```

   Sign in with your ChatGPT account. The last command should say that you are logged in.

3. Download a copy of the toolkit into your home folder:

   ```powershell
   Set-Location $HOME
   git clone https://github.com/AbfCodes/claude-codex-crew.git claude-codex-crew
   Set-Location ./claude-codex-crew
   ```

   The first command moves to your home folder. Git prints `Cloning into 'claude-codex-crew'...` and download progress. The last command moves into that folder; your prompt should end in `claude-codex-crew`.

4. Install the toolkit for your account:

   ```powershell
   pwsh -NoProfile -File ./install.ps1
   ```

   The installer checks your tools and sign-in, copies the crew scripts, adds the rules Claude follows, and sets the terminal status line if you do not already have a different one. Look for `Done. Check it with:`. An existing crew configuration stays in place, so an update does not replace your thresholds automatically.

5. Start a new local Claude Code session in your project folder. In the terminal, run `claude`; in the desktop app, select **Code** and choose the folder. The Chat tab and cloud sessions do not use this toolkit.

## Using local models

Ollama is optional. It runs suitable jobs on your own machine without using your Codex allowance.

1. Install Ollama from `ollama.com/download`, then open the Ollama app or run `ollama serve` if it isn't already running.
2. In a terminal, download the base models you want:

   ```powershell
   ollama pull qwen3.5:4b
   ollama pull qwen3.5:9b
   ```

3. Run `pwsh -NoProfile -File ./install.ps1` from the toolkit folder. It creates the crew variants for the downloaded models. Alternatively, run the installer with `-PullLocalModels` to download missing base models as well. When updating an older install, copy the local tier definitions and settings from the new `crew/crew.json` into your installed `crew.json`, or back up your existing file and reinstall with `-ResetConfig` to use all defaults.
4. Run `crew doctor` to check whether Ollama is up and the crew models are present. Ask Claude to use `local` for routine work or `local-plus` for a small feature, test, or docs change.

Use the tagged crew variants, not the base model names. Each variant sets the context to 32,768 tokens so Codex does not request the model's full context, which can spill to the CPU. Local jobs have their own slot and Claude reviews their changes the same way it reviews Codex changes.

By default, a ready Ollama gets `bulk` jobs as `local` and `standard` jobs as `local-plus`. Turn off `routing.localFirst` in `crew.json` to prefer Codex in normal mode. With fallback enabled, the same jobs still move to Ollama if Codex is saving usage or out of allowance. Use `-NoLocal` to force Codex for a particular job. Reviews and `hard` jobs stay on Codex. With `-Queue`, an explicitly local job can wait for Ollama to come back or a local slot to open.

### Use a different local model

To use a larger model, change `baseModel`, `model` and `contextTokens` for the `local` and `local-plus` tiers in `~/.claude/codex-crew/crew.json`. Both tiers may name the same model. Set `effort` to a thinking level the model supports; Qwen4, for example, takes `low`, `high` or `xhigh` but not `medium`.

When the model named in `model` is not installed but `baseModel` is, the crew creates it from `baseModel` with `contextTokens` as `num_ctx`. When neither is installed, local-first jobs go to Codex, while a job that names a local tier is refused and tells you which model to pull.

Run `crew doctor` afterwards to check the setup.

## Daily use

Just ask Claude for work in the Code session. For example: “Find why this test fails and fix it.” Claude decides what to hand to Codex and checks its work before applying changes. You can ask “What is Codex doing?” at any time.

On Windows, the installer adds `crew.cmd` to the user WindowsApps folder. On macOS or Linux, add the printed alias to your shell profile. Run `crew help` for commands and `crew doctor` for an installation check. Use `crew doctor -Fix` only when you want it to apply repairs; it may download missing Ollama models.

To open the live jobs board, run this in a separate PowerShell 7 window:

```powershell
crew jobs -Watch
```

The board shows running, waiting, and recent jobs. A fresh install says `No Codex jobs yet.` Press Ctrl+C to stop watching. This does not stop the jobs.

To see how much of each plan you have used and when the allowance renews, run:

```powershell
crew status
```

Look for `Claude`, `Codex`, `Mode`, and `Queue`. Both plans refresh automatically, and each reading shows its age. A question mark means the number is not known yet. If Claude's reading is still old or missing, ask Claude to read its desktop usage card (`get_usage`) and save it with `crew usage -SetClaude5h` as a fallback.

The Control Room's System page shows each reading's source and any refresh error. Use **Refresh now** there or in Settings to request a fresh reading. Readings over 15 minutes old are marked old and do not raise usage alerts, though an active Codex limit still does.

## See why work is slow and what local models are good at

The crew keeps a private record of how each job went, on your computer only. It never stores your prompts, briefs, code, changes or results. See [TELEMETRY.md](TELEMETRY.md) for exactly what is kept and for how long.

- **Why was that slow?** Run `crew analyze -Since 7d`. It shows typical and slow times for each worker, where the time went (waiting in line, loading the model, the work itself), and the ten slowest jobs with a likely cause: waiting for a slot or limit, the local model not fitting in GPU memory, a slow or overheating model, running on battery, a slow network, or the crew waiting on itself.
- **One job in detail:** add `-Job <id>` to see its timeline next to the computer's CPU, GPU and network state at the time.
- **Weekly report:** add `-Weekly` for jobs per worker, usage against pace, and how much work local models took on.
- **What can local models be trusted with?** After Claude reviews a job it records a verdict (accepted, accepted with fixes, or rejected). `-Scorecard` turns those verdicts into a grid of model and kind of work (docs, tests, bugfix and so on) marked reliable, use with review, avoid, or not enough data yet. Set `"useScorecard": true` under `routing` in `crew.json` to send work a local model should avoid straight to Codex.
- **Charts:** the Control Room's Insights page shows the same information as charts, for all projects or one.
- **Turn it off:** set `"telemetry": { "enabled": false }` in `crew.json`.

## Project profiles

Run `crew init` in a repository, or `crew init -Path <repo>` from anywhere, to create `.crew.json` at its git root. It suggests verification commands based on Node.js, Python, Rust, Go, .NET, or PowerShell files. Review the suggestions and replace the placeholder notes. Use `-Force` only to replace an existing profile.

All fields are optional. For example:

```json
{
  "test": "npm test",
  "lint": "npm run lint",
  "typecheck": "tsc --noEmit",
  "build": "npm run build",
  "allowedPaths": ["src/*", "tests/*"],
  "forbiddenPaths": [".git/*", ".env", ".env.*", "**/*.pem", "*.lock"],
  "tiers": { "docs": "local-plus", "tests": "local-plus" },
  "notes": "Keep changes small and reuse the existing test fixtures."
}
```

Read and write jobs receive the configured commands and notes in their prompts; the runner does not execute the commands itself or use `tiers` to override routing. Claude uses the commands to verify worker diffs. For write jobs, `allowedPaths` is the default only when `-AllowedFiles` is omitted. `forbiddenPaths` always takes priority. Both lists use case-insensitive repo-relative patterns and apply to changes reported by Git. As with the allowlist, the guard leaves pre-existing dirty paths in place during `write-inplace` jobs and reports them separately.

## Open the Control Room

Run `crew app`, or open **Crew Control Room** from the Windows Start menu. It starts a small local server in the background if none is running and opens the app in its own window. If port 4777 is already in use, add `-Port 4780`. Stop it with `crew app -Stop`. `crew dashboard` still runs the server in the current terminal.

The **Crew board** on Home and Tasks shows worker slots, the current step and elapsed time, and why each queued task is waiting. Typical times are comparisons, not progress percentages or deadlines. Select a task to open its panel, or select Claude's review count to see tasks awaiting a verdict. **Just finished** shows up to five outcomes from the past ten minutes. After at least two minutes away, a dismissible summary shows what changed. The top bar says **Live** when polling succeeds and **Not connected** when it fails.

- **Simple or Advanced:** the switch is at the top right. It keeps your page, project and open task.
- **Create a branch:** enable `"controlRoom": { "applyPatches": true }` in crew.json to offer branch creation from a finished write task in either mode. Review the complete patch, then confirm the repository, base commit, branch and files. The changes are committed to a new branch. Your working folder is not touched. Review the copyable `git log`, `git diff` and `git merge` commands yourself; Advanced also shows the commit hash. Delete the branch from the panel only while it has not moved and is not checked out. If the app cannot verify the complete patch or base, create the branch yourself.
- **Projects:** pick one at the top of the sidebar, or stay in **All projects**. Inside a project, everything you see belongs to it, and the app takes on its colour.
- **Tasks:** pick Today, 7 days, 30 days, or All time next to the heading. Starting, Running and Waiting tasks stay visible in every range. All time shows all tasks available to the page; crew figures cover the last 90 days.
- **Model and effort:** the badge uses plain labels in Simple mode; hover for the recorded values, or switch to Advanced for the exact model and effort and sortable columns. Select an Advanced task ID to copy the full ID.
- **Filter tasks:** open Worker, Model or Effort for values and counts in the current project scope and range. Select a crew card or a row's model badge for a shortcut. Remove a filter with its × or use **Clear filters**. Advanced also has Tier, Category and Session filters.
- **Cancel waiting work:** run `crew cancel <id>` with the job ID or a unique prefix. Only Waiting (queued) jobs can be cancelled. The task moves to Finished with a neutral Cancelled status and no failure alert.
- **Project details:** open a project and choose **Edit details**. Empty overrides fall back to what the repository says. To share defaults with a team, add a `project` block to `.crew.json`:

```json
{
  "project": {
    "name": "Storefront",
    "description": "The public shop and its admin area",
    "owner": "Web team",
    "environment": "production",
    "priority": "high",
    "dependsOn": ["payments-api"]
  }
}
```

- **Find anything:** press Ctrl+K. Press ? for all shortcuts.

If Windows reports `Access is denied` when starting the listener, ask an administrator to reserve the exact loopback URL for your account. The dashboard does not change HTTP permissions.

The app refreshes by itself. Open a task to see what was asked, what happened and what to do next. Copying a command does not run it.

## What the mode means

The mode tells Claude who should do the work. The percentages below are defaults and apply to either usage window.

| Mode | What it means for you |
|---|---|
| `normal` | Local models handle suitable work first, then Codex. Claude plans and checks it. |
| `claude-saver` | At 60% Claude usage or when Claude is over weekly pace, Claude only plans, writes job instructions, reviews, and applies changes. Local models and Codex take the rest. Claude keeps replies short and uses only Haiku or Sonnet if it needs a helper. |
| `claude-critical` | At 85% Claude usage, Claude only checks finished jobs, accepts or rejects changes, writes short instructions, and queues jobs. It leaves a note before running out and tells you when the allowance renews. |
| `codex-saver` | At 80% Codex usage or when Codex is over weekly pace, prefer local jobs and ask Codex to review only risky changes. The runner blocks the `hard` tier. |
| `codex-out` | At 98% Codex usage, or when Codex reports a limit, jobs that need Codex can wait in line. Claude still plans and reviews; it does not take over large jobs. |
| `both-low` | Claude is in its reserve and Codex is at its limit. Claude follows the same rules as `claude-critical` and tells you both reset times. |

**Steering reserve:** Claude saves the last 15% of its five-hour and weekly allowances for writing job instructions, checking finished work, and applying changes. It does not start large jobs of its own that would use that reserve.

**Weekly pace:** If 24% of the week has passed and a plan has used 49%, the board and usage view show `week 49% (pace 24%) over pace`. The default cushion is 10 percentage points, so a plan can enter saver mode before the usual cutoff.

## When an allowance runs out

- Claude can put jobs in a queue, a waiting line, by using `-Queue`. A background script starts them when their provider is ready and a slot opens. Local jobs do not wait for Codex to reset. Keep the computer running; closing Claude does not stop the background script.
- If Codex hits its limit during a job, the runner puts it back in line when it still has attempts left. The job starts over rather than continuing from where it stopped.
- Run `pwsh -NoProfile -File ./install.ps1 -Heartbeat` to check the queue every ten minutes. It restarts a stopped dispatcher, clears stale locks, and logs its actions to `heartbeat.log` without making model requests itself. Uninstall removes the schedule.
- At its steering reserve or before stopping with work left, Claude saves a handoff with `crew usage -Handoff`. In the desktop app it can schedule a single resume for five minutes after the five-hour reset if the task's permission mode allows it to proceed. The resumed session reads and continues the open notes, then closes them; with no open notes it does nothing. If the mode can't be set, or in the terminal, Claude tells you when to return instead.

## What keeps your files safe

- **Sandbox:** The runner limits where Codex can write. Read and review jobs cannot edit files. Write jobs normally use a separate copy rather than your live project.
- **Private copy:** The separate copy starts from the last version saved in Git, not your uncommitted changes. The `write-inplace` mode is an exception: it edits the live project and should only run when nothing else is editing it.
- **Backups:** The installer backs up existing settings and instructions before changing them. These are not backups of your project or of replaced files in the crew folder.
- **Review before apply:** For separate-copy jobs, Claude reads the proposed changes and checks them before accepting or rejecting them. Do not put passwords or keys in job instructions.

## Troubleshooting

| Problem | What to do |
|---|---|
| Codex is not signed in | Repeat the sign-in and sign-in check in setup step 2. |
| `pwsh` is missing | Reinstall PowerShell 7.5 or newer, then open a new window and try the version check in step 1. Windows PowerShell 5.1 is not enough. |
| The status line is missing | The crew status line only appears in terminal sessions. Use `crew status` or the Control Room's System page to see usage. The installer keeps any other status line you already set. |
| A job stays queued | Check the usage and jobs board first. If Codex has reset and a slot is free, read the dispatcher log with the command below. |
| A desktop resume stalls at its first permission prompt | Scheduled tasks start in the default permission mode. Pick Auto (or your preferred mode) in the app's mode menu before creating new tasks so they keep that mode, or edit the scheduled task's mode in the app. If the mode can't be set, have Claude tell you the reset time instead of scheduling a resume. |
| Claude can't register the Windows heartbeat with `schtasks` | Run `pwsh -NoProfile -File ./install.ps1 -Heartbeat` from the repo yourself, or run `crew doctor -Fix` in your terminal. |

```powershell
Get-Content "$HOME/.claude/codex-crew/dispatcher.log" -Tail 30
```

The log shows when the background script started, whether it is waiting for a reset, and which jobs it tried to start. If the file is missing, there is no dispatcher log to inspect. Tell Claude the job ID and what the usage screen shows.

To uninstall, wait for work to finish and run this from the toolkit folder you downloaded in step 3:

```powershell
pwsh -NoProfile -File ./uninstall.ps1
```

Look for `Uninstalled.` The command removes the crew rules and crew status line. It leaves the installed scripts, job history, and Codex settings alone. If you also want to delete the crew folder and its job history, use this instead:

```powershell
pwsh -NoProfile -File ./uninstall.ps1 -RemoveFiles
```

Look for `Deleted` followed by the crew folder path, then `Uninstalled.`

## Glossary

| Term | Meaning |
|---|---|
| Repo | Short for repository: a project folder whose history Git tracks. |
| Worktree | A separate working copy of a Git project. Codex can edit it without editing the main copy. |
| Patch | A file that describes the changes to apply to a project. |
| Tier | A job setting such as `bulk` or `hard`. It sets which Codex model does the work, how much effort it uses, and the default time limit. |
| Limit window | A period, such as five hours or a week, with its own usage allowance and reset time. |
| Status line | A short line in Claude Code's terminal view that shows usage and job counts. |
