# Roadmap

Where claude-codex-crew is heading after v0.2. Nothing here is built yet unless marked done.

## Recommendation

Keep building `claude-codex-crew`. Do not replace it with AgentBridge.

AgentBridge is a good provider adapter, but our project has a stronger product direction: Claude acts as the lead, Codex/local models act as workers, and every task passes through limits, queues, worktrees, review, and approval.

Target architecture:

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
Interactive Control Room
```

## Gaps to close (what generic agent bridges lack)

1. A real task lifecycle: planned → dispatched → working → submitted → reviewed → approved → applied.
2. Artifact lineage: request → Claude brief → provider decision → worker session → files changed → tests run → reviewer result → approval → applied commit.
3. Strong provider policies: availability, usage limits, reset times, model capability, cost, privacy level, task risk, required tools, whether the model can safely edit files.
4. Durable sessions: resume from the last event after a crash.
5. Permission boundaries per task: allowed paths, read/write mode, command restrictions, network access, branch creation, approval required.
6. Conflict prevention: file claims or workspace reservations for parallel workers.
7. Human-readable communication: structured agent messages, not hidden terminal output.
8. Replay and debugging: why a provider was selected, why a task was queued, what each agent saw, why a patch was accepted or rejected.
9. Quality gates: tests, lint, type checking, security review, local-model second opinions, patch-size limits, changed-file policy checks.
10. A true operational UI showing what is happening now.

## Product structure

- Core orchestrator with provider-neutral contracts: Provider, Session, Task, Message, Artifact, Review, UsageWindow, PolicyDecision.
- Provider adapters: Claude Code, Codex CLI, Ollama, LM Studio, llama.cpp server, OpenAI-compatible endpoints, AgentBridge-compatible providers.
- Event store: append-only local SQLite log (events, sessions, tasks, messages, artifacts, usage_snapshots, provider_health, file_claims, approvals). UI state is derived from events.
- Local dashboard server (`crew serve`): binds to 127.0.0.1 only, no cloud account, read-only by default, explicit approval for risky actions, live updates via SSE or WebSockets.

## UI: Crew Control Room

Three columns: navigation (Overview, Sessions, Messages, Tasks, Artifacts, Usage, Provider health, Settings); operational workspace (tasks, parallel sessions, agent communication, queue, timeline, patch/review progress, routing decisions); inspector (role, provider/model, permissions, current action, files touched, messages, usage, controls, approvals).

Key views: Overview (what is running, who, what is waiting, what needs approval, why this provider), Session view, Communication graph, Parallel-work swimlanes, Artifact view with apply/reject and rollback.

## Roadmap

### P0 — required before calling it complete
- Provider-neutral adapter interface
- Ollama/local-model adapter (done in v0.2: local and local-plus tiers)
- Durable event log
- Resumable sessions
- Provider health checks
- Structured task lifecycle
- File claims for parallel work
- Local-only dashboard
- Patch and approval inspector
- Security policy enforcement

### P1 — differentiating features
- Live agent communication graph
- Parallel-session swimlanes
- Usage and reset timeline
- Provider routing explanation
- Task replay
- Searchable event history
- Local-model benchmark panel
- Automatic model capability detection
- Human approval queue

### P2 — advanced
- Multi-project dashboard
- Remote workers
- Team sharing
- Scheduled jobs
- Cost analytics
- Provider performance comparison
- Automatic retry strategy learning
- Plugin SDK for third-party agents

Positioning: a local-first, policy-controlled operating system for Claude, Codex, and local coding agents.
