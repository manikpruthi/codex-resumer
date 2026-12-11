# AGENTS.md

Guidance for coding agents working in `codex-resumer`.

## Architecture

- `Sources/Core.swift`: testable non-UI core (`Settings`, `ChatDB`, `Window`, `Limits`, `ResumePolicy`, `CodexCLI`).
- `Sources/main.swift`: AppKit menu-bar UI (`App`), Accessibility typing (`Typist`), and `--dump` / `--snapshot` CLI entrypoints.
- `Tests/`: offline unit/fixture tests (`Tests/CodexResumerTests.swift`) and static fixtures (`Tests/Fixtures/`).
- `build.sh`, `test.sh`, `package.sh`: Apple Silicon (`arm64`) build, offline verification, and DMG packaging scripts.

## Non-Negotiable Rules

1. **Apple Silicon (`arm64`) default**: keep `arm64` as the default target across `build.sh`, `test.sh`, `package.sh`, docs, and CI (`macos-15`).
2. **Offline tests only**: never drive live Codex chats, touch `~/.codex`, or require live accounts in tests or CI. Use `Tests/Fixtures/` with `CODEX_HOME` and `CODEX_RESUMER_CODEX_BIN`.
3. **Manual GitHub Actions only**: `.github/workflows/build-and-package.yml` (`Build & Package (arm64)`) must stay `workflow_dispatch`-only with `permissions: contents: read`, no automatic triggers (`push`, `pull_request`, `schedule`), no GitHub Releases, and no secrets.

## Verification

Run locally before pushing:

```bash
./test.sh
./package.sh
```

See [docs/releasing.md](docs/releasing.md) for the manual GitHub Actions workflow, artifact verification, and physical-Mac-only checks.
