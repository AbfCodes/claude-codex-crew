# Changelog

## [Unreleased]

### Added

- Add **Refresh all** to Insights, System, Event log and Running now. One click reloads every telemetry feed at once, shows its progress and the last successful refresh, and marks any section it could not update as stale while keeping its last data.
- Add **Running now**, a read-only view of every running task across all models, grouped by project, with per-project counts, fold-away lists and project and model filters.
- Rebuild the Control Room as an app with its own window: `crew app` starts it in the background and opens it, `crew app -Stop` stops it, and the Windows installer adds a Start menu shortcut.
- Organise work by project. Clones and worktrees of one repository are one project, with a name, purpose, owner, environment, priority, health and dependencies that you can edit in the app or share in the `project` block of `.crew.json`.
- Add Simple and Advanced modes, alerts with a next step, a task panel with timeline, changes and logs, an event log, a project switcher and a command palette.
- Serve `/api/job`, `/api/events` and project-filtered `/api/analytics`; state now includes projects and alerts.
- Give local workers read, edit and create file tools limited to the job folder, because Codex's own patch tool does not work through Ollama.

### Changed

- Control Room review fixes: the Crew board lists three waiting tasks per worker and folds the rest away so task lists stay in view; task and Running now tables keep their column names on narrow screens; the not-connected banner is announced and has a **Retry now** button; the browser tab title names the section and project; chart axes no longer repeat the same date or cut two model names to the same text; and category names such as UI keep their capitals.
- Replace Control Room in-place patch application with confirmed branch creation on the job's base commit in a private worktree. The user's working folder, index and HEAD are left untouched; the app offers review, merge and guarded branch deletion.

- Serve the Control Room from files under a strict content security policy. Its only writes are project details and dismissed alerts.
- Count an endpoint as reachable when it answers with any HTTP status below 500.

### Fixed

- Keep the last known Codex usage when Codex logs an empty reading after reaching its limit.
- Pass a single option such as `crew dashboard -Open` to its command whole instead of letter by letter.
- Send a job to Codex instead of refusing it when local-first routing picks a model that is not installed.
- Tell Codex the real context window of local models, and stop asking workers for an encoding Windows PowerShell does not have.

## [0.3.0] - 2026-12-09

### Added

- Add `crew analyze` (summary with slow-job causes, `-Job`, `-Scorecard`, `-Weekly`, `-Export`), `crew verdict` for review verdicts, a model scorecard with opt-in `routing.useScorecard`, and an Analytics section in the Control Room.
- Add per-project `.crew.json` profiles for verification commands, worker notes and path guards, with `crew init` to generate a starter profile.
- Record local telemetry: job events with per-step timings, system snapshots and network checks under `<crew>/telemetry/`, with `-Category` on the runner and an opt-out in `crew.json`.
- Add a single `crew` command and a read-only installer health check with optional repairs via `crew doctor -Fix`.
- Scan added lines for secrets after output guards and withhold apply instructions when a secret is found.
- Restore newly broken UTF-8, warn about large deletions and removed Markdown headings, and keep writes to large allowed files on Codex. (#51, #52, #53)
- Guard dispatcher startup and stale-lock cleanup, and let doctor stop duplicate dispatchers when it can identify the lock holder.

### Changed

- Fail the test suite when a section stops on an error or the check count differs from the expected count.
- Treat recently passed Codex reset times as reached, show the day and time remaining for resets, and report limit markers even when session logs are missing.
- Document desktop resume permission modes and manual heartbeat registration; doctor flags missing or outdated heartbeat tasks.

## [0.2.0] - 2026-12-08

### Added

- Local model tiers on Ollama (`local` 4B, `local-plus` 9B) with fixed-context models, separate local slots and automatic fallback when Codex usage is high.
- Local-first routing: bulk and standard work go to ready local tiers by default; `-NoLocal` forces Codex.
- Weekly pacing: usage is compared with elapsed time and a plan that is over pace switches to saver mode.
- Ten-minute heartbeat scheduled task and desktop handoff auto-resume rules.
- Output guards: `-AllowedFiles` discards changes outside the allowed paths, and BOMs a job introduces are stripped.
- Crew Control Room: a local, read-only dashboard (`crew-dashboard.ps1`) on 127.0.0.1.
- Roadmap, master overview page, interactive roadmap page and a docs index in reading order.

### Changed

- Background processes on Windows (heartbeat, dispatcher, queued runners) run through `conhost --headless`, with an update-proof pwsh path, so no windows appear.
- CI gates on Windows; Linux and macOS run without blocking merges.
- Faster, less flaky tests with configurable dispatcher polling and second-level job timeouts.
- Job records and usage files are replaced atomically, so readers never break a running job.
- Routing, job lifecycle and scheduler internals are documented.

## [0.1.0] - 2026-12-07

### Added

- Codex runner with job tiers, read and write modes, and hard limits on time, concurrency, and hard-tier use.
- Live jobs board for running, queued, and recent jobs across local sessions.
- Routing based on Claude and Codex usage, with the last 15% of Claude's allowance reserved for steering.
- Job queue, background dispatcher, and handoff notes for resuming work after a usage reset.
- Installer and uninstaller for Windows, macOS, and Linux.
- Beginner guide, architecture documentation, and system diagram.
- End-to-end tests with a Codex stand-in and a GitHub Actions CI workflow on Ubuntu.
