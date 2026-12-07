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

## v0.2 · Local first (finishing now)

Free local models take the heavy lifting; paid plans are paced.

- **Done** · Local model tiers on Ollama (4B and 9B)
- **Done** · Local-first routing with automatic fallback
- **Done** · Weekly pacing for Claude and Codex
- **Done** · Heartbeat scheduled task and Claude auto-resume
- **In progress** · Headless background processes on Windows
- **In progress** · Output guards: allowed files, no added byte-order marks
- **In progress** · Control Room: local read-only dashboard
- **In progress** · Master overview, roadmap and consolidated docs

## v0.3 · Control plane (next)

A durable core that any agent can plug into.

- **Not started** · Provider-neutral adapter interface
- **Not started** · Append-only event log in SQLite
- **Not started** · Resumable sessions after a crash
- **Not started** · Task lifecycle: planned, dispatched, working, submitted, reviewed, approved, applied
- **Not started** · File claims for safe parallel work
- **Not started** · Per-task policy: paths, commands, network, approval
- **Not started** · Provider health checks

## v0.4 · Control Room (planned)

See and steer everything from one screen.

- **Not started** · Approval queue and patch inspector with apply and reject
- **Not started** · Agent communication graph
- **Not started** · Parallel-work swimlanes and a usage and reset timeline
- **Not started** · Routing explanations: why this worker, why this wait
- **Not started** · Task replay and searchable history

## v0.5 · More workers (planned)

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
