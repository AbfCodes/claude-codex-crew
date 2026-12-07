# Changelog

## [Unreleased]

- Add optional Ollama tiers with fixed-context models, separate local slots, and automatic fallback when Codex usage is high.

## [0.1.0] - 2026-12-07

### Added

- Codex runner with job tiers, read and write modes, and hard limits on time, concurrency, and hard-tier use.
- Live jobs board for running, queued, and recent jobs across local sessions.
- Routing based on Claude and Codex usage, with the last 15% of Claude's allowance reserved for steering.
- Job queue, background dispatcher, and handoff notes for resuming work after a usage reset.
- Installer and uninstaller for Windows, macOS, and Linux.
- Beginner guide, architecture documentation, and system diagram.
- End-to-end tests with a Codex stand-in and a GitHub Actions CI workflow on Ubuntu.
