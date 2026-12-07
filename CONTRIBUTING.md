# Contributing to Claude–Codex Crew

Thanks for helping improve the orchestration, safeguards, and developer experience of this project.

## Good contributions

- Improve routing logic, limits, observability, or failure handling.
- Add focused tests that run without a Codex account or paid model usage.
- Clarify the operating model, setup steps, or examples.
- Report reproducible bugs with the command used, expected result, and actual result.

Please discuss a significant design change in an issue before investing in a large implementation.

## Local setup and checks

The end-to-end suite uses a Codex CLI stand-in. It does not use a Codex account or quota.

Requirements:

- PowerShell 7.5 or later (`pwsh`)
- Git
- Bash on Linux or macOS; Node.js on Windows for the Codex stand-in

Run the suite from the repository root on Linux or macOS:

```bash
bash tests/run.sh
```

On Windows:

```powershell
pwsh -NoProfile -File tests/run.ps1
```

CI lints the PowerShell scripts with PSScriptAnalyzer on Ubuntu and runs the suite on Ubuntu, macOS and Windows.

## Change guidelines

1. Keep each change focused and explain its user impact.
2. Add or update tests when behavior changes.
3. Update documentation when commands, configuration, limits, or model-routing behavior changes.
4. Do not commit credentials, API keys, local configuration, generated transcripts, or personal paths.
5. Preserve the project’s principle: orchestration must have explicit limits and observable outcomes.

## Pull requests

Open a pull request with a short description, the validation you ran, and any known limitations. Small, reviewable pull requests are easier to test and merge.

By contributing, you agree that your contribution may be distributed under this repository’s MIT License.
