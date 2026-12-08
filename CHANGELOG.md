# Changelog

## [Unreleased]

- Guard write-job output with optional file scopes and automatic removal of newly added UTF-8 BOMs.
- Scan added lines for secrets after output guards and withhold apply instructions when a secret is found.
- Add optional Ollama tiers with fixed-context models, separate local slots, and automatic fallback when Codex usage is high.
- Compare weekly usage with elapsed time and show when either plan is over pace.
- Route bulk and standard work to ready local tiers by default; use `-NoLocal` to force Codex.
- Add an optional ten-minute dispatcher heartbeat and desktop handoff resume rules.
- Document the routing, job lifecycle, and scheduler internals.
- Speed up the test suite with configurable dispatcher polling and job timeouts in seconds.
- Add a local, read-only Control Room for jobs, patch review, usage, and worker status.

## [0.1.0] - 2026-12-07

### Added

- Codex runner with job tiers, read and write modes, and hard limits on time, concurrency, and hard-tier use.
- Live jobs board for running, queued, and recent jobs across local sessions.
- Routing based on Claude and Codex usage, with the last 15% of Claude's allowance reserved for steering.
- Job queue, background dispatcher, and handoff notes for resuming work after a usage reset.
- Installer and uninstaller for Windows, macOS, and Linux.
- Beginner guide, architecture documentation, and system diagram.
- End-to-end tests with a Codex stand-in and a GitHub Actions CI workflow on Ubuntu.
