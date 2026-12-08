# Roadmap

Interactive version: [docs/roadmap.html](docs/roadmap.html). Planned items are tracked as
[issues labelled `roadmap`](https://github.com/AbfCodes/claude-codex-crew/issues?q=is%3Aopen+label%3Aroadmap).

claude-codex-crew is a local-first, policy-controlled crew for coding agents. Claude leads:
it plans, writes briefs, reviews and applies. Codex and local models do the labour, and
every task passes through limits, queues, worktrees, review and approval. The next step is
a durable control plane that any agent can plug into, with a Control Room to see and steer it.

```text
Claude / Human
      ↓
Crew Orchestrator
      ↓
Provider Router
 ┌─────────────┬──────────────┬──────────────┐
 │ Claude Code │ Codex CLI    │ Local models │
 │             │              │ Ollama/LM    │
 └─────────────┴──────────────┴──────────────┘
      ↓
Events → Sessions → Messages → Patches → Reviews
      ↓
Control Room
```

Status: **Done**, **In progress**, **Not started**.

## v0.1 · Foundation (shipped Dec 2026)

Claude leads, Codex works, inside hard limits.

- **Done** · Runner with tiers, modes and a sandbox per mode
- **Done** · Limits: 3 jobs at once, 5 hard jobs a day, time limits, secret checks
- **Done** · Usage-aware routing and the steering reserve
- **Done** · Queue, dispatcher and handoff notes
- **Done** · Jobs board and status line
- **Done** · Windows, macOS and Linux scripts; installer and uninstaller
- **Done** · End-to-end tests without a Codex account; CI on three systems

## v0.2 · Local first (shipped Dec 2026)

Free local models take the heavy lifting; paid plans are paced.

- **Done** · Local model tiers on Ollama (4B and 9B)
- **Done** · Local-first routing with automatic fallback
- **Done** · Weekly pacing for Claude and Codex
- **Done** · Heartbeat scheduled task and Claude auto-resume
- **Done** · Headless background processes on Windows
- **Done** · Output guards: allowed files, no added byte-order marks
- **Done** · Control Room: local read-only dashboard
- **Done** · Master overview, roadmap and consolidated docs

## v0.3 · Daily driver (now)

Ready for daily use on real projects.

- **Not started** · crew doctor: one health check with safe fixes
- **Not started** · Single crew command
- **Not started** · Per-project profile (.crew.json) and crew init
- **Not started** · Patch secret scan
- **Not started** · Telemetry: job events, system and network snapshots
- **Not started** · Analytics and the Control Room Analytics tab
- **Not started** · Model scorecard: which work each local model can be trusted with
- **Not started** · crew bench: run a fixed task set on each local model to seed the scorecard

## v0.4 · Control plane (next)

A durable core that any agent can plug into.

- **Not started** · Provider-neutral adapter interface
- **Not started** · Append-only event log in SQLite
- **Not started** · Resumable sessions after a crash
- **Not started** · Task lifecycle: planned, dispatched, working, submitted, reviewed, approved, applied
- **Not started** · File claims for safe parallel work
- **Not started** · Per-task policy: paths, commands, network, approval
- **Not started** · Provider health checks

## v0.5 · Control Room (planned)

See and steer everything from one screen.

- **Not started** · Approval queue and patch inspector with apply and reject
- **Not started** · Agent communication graph
- **Not started** · Parallel-work swimlanes and a usage and reset timeline
- **Not started** · Routing explanations: why this worker, why this wait
- **Not started** · Task replay and searchable history

## v0.6 · More workers (planned)

Bring the agents and models you already use.

- **Not started** · Adapters for LM Studio, llama.cpp and OpenAI-compatible servers
- **Not started** · AgentBridge-compatible provider adapter
- **Not started** · Automatic model capability detection
- **Not started** · Local model benchmark panel

## v1.0 · Stable (planned)

Dependable on every platform, extensible by others.

- **Not started** · Full macOS and Linux parity, tested daily
- **Not started** · Plugin SDK for third-party agents
- **Not started** · Documentation site and examples
- **Not started** · Multi-project dashboard

## Beyond · Ideas (exploring)

Where a community could take it.

- **Not started** · Remote workers and team sharing
- **Not started** · Cost analytics and provider comparison
- **Not started** · Learning retry strategies from history

## Known gaps

Rough edges found while using the crew are tracked as [issues labelled `gap`](https://github.com/AbfCodes/claude-codex-crew/issues?q=is%3Aopen+label%3Agap):

- [#35](https://github.com/AbfCodes/claude-codex-crew/issues/35) Claude usage is not captured automatically in desktop sessions
- [#36](https://github.com/AbfCodes/claude-codex-crew/issues/36) Scheduled auto-resume runs may stop for permission prompts
- [#37](https://github.com/AbfCodes/claude-codex-crew/issues/37) Heartbeat registration needs the user when Claude runs in auto mode
- [#38](https://github.com/AbfCodes/claude-codex-crew/issues/38) Recognise more Codex usage-limit message formats
- [#39](https://github.com/AbfCodes/claude-codex-crew/issues/39) Scriptable JSON output for status and jobs
- [#40](https://github.com/AbfCodes/claude-codex-crew/issues/40) Installer dry run (-WhatIf)
- [#41](https://github.com/AbfCodes/claude-codex-crew/issues/41) Weekly usage and value report
- [#42](https://github.com/AbfCodes/claude-codex-crew/issues/42) macOS and Linux hardening after Windows is stable
- [#51](https://github.com/AbfCodes/claude-codex-crew/issues/51) Local 9B model corrupts non-ASCII text when editing Markdown
- [#52](https://github.com/AbfCodes/claude-codex-crew/issues/52) Large-deletion guard for write jobs
- [#53](https://github.com/AbfCodes/claude-codex-crew/issues/53) Route large file edits away from local tiers
