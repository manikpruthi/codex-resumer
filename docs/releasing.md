# Releasing and Manual CI Builds

`codex-resumer` builds and packages **Apple Silicon (`arm64`)** artifacts on GitHub Actions strictly on demand. There are no automatic `push`, `pull_request`, or `schedule` triggers, and the workflow does not publish GitHub Releases.

## Workflow Details

- **Workflow name**: `Build & Package (arm64)`
- **Workflow file**: `.github/workflows/build-and-package.yml`
- **Runner**: `macos-15` (`arm64`)
- **Trigger**: `workflow_dispatch` only
- **Permissions**: `contents: read` (no secrets)

## How to Run a Build

1. Commit and push your changes to `main`.
2. In GitHub, open **Actions → Build & Package (arm64) → Run workflow**, select branch `main`, and click **Run workflow** (or run `gh workflow run build-and-package.yml --ref main`).

## What Runs on GitHub

1. Checks out the repository with `persist-credentials: false`.
2. Verifies the runner is `arm64` and logs `sw_vers` and `swiftc --version`.
3. Runs `./test.sh`, which:
   - Compiles and runs `Tests/CodexResumerTests.swift` against offline fixtures in `Tests/Fixtures/` (reset-limit JSON payloads, mock `codex app-server` stdio JSON-RPC, SQLite `thread_history_1.sqlite` + `state_5.sqlite` session selection, and retry/cooldown rules).
   - Builds `Codex Resumer.app` for `arm64` via `./build.sh release`.
   - Verifies `lipo -archs` equals `arm64` and `codesign --verify --strict`.
   - Runs `CodexResumer --dump` against temporary offline SQLite databases (`CODEX_HOME`) and the mock `codex` script (`CODEX_RESUMER_CODEX_BIN`). Live Codex chats are never driven.
4. Runs `./package.sh` to create `release/CodexResumer-<version>-arm64.dmg` and `release/SHA256SUMS.txt`.
5. Verifies `SHA256SUMS.txt`, mounts the DMG read-only, and checks `lipo -archs` (`arm64`) and `codesign --verify --strict` on the packaged `.app`.
6. Uploads the `codex-resumer-arm64-dmg` artifact with `retention-days: 7`.

## Downloading and Installing the Artifact

1. Download `codex-resumer-arm64-dmg` from the workflow run's **Artifacts** section (or via `gh run download <run-id> -n codex-resumer-arm64-dmg`).
2. Verify the checksum before opening:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt
   ```
3. Open `CodexResumer-<version>-arm64.dmg` and drag **Codex Resumer** to **Applications**.
4. **Ad-hoc signed / not notarized**: builds are ad-hoc signed (`codesign --force --sign -`) with no Developer ID certificate and no Apple notarization. macOS Gatekeeper quarantines downloaded artifacts, so on first launch either right-click **Codex Resumer.app → Open** (or allow it in **System Settings → Privacy & Security → Open Anyway**) or clear quarantine after verifying the checksum:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Codex Resumer.app"
   ```

## What Still Needs a Physical Mac

CI validates compilation, offline fixture logic, packaging, architecture, and ad-hoc signature integrity, but cannot exercise live desktop behavior. Verify these manually on an Apple Silicon Mac:

- Granting **Accessibility** access in **System Settings → Privacy & Security → Accessibility** (re-grant after each new build because ad-hoc signing binds TCC to the exact binary).
- Live `codex app-server` `account/rateLimits/read` against your signed-in local Codex install.
- Opening `codex://threads/<id>`, focusing the Electron composer via the accessibility tree, and typing the resume message + Return into `Codex.app` / `ChatGPT.app`.
- Menu-bar icon/tooltip rendering, `--snapshot`, and **Launch at Login** (`SMAppService.mainApp`).
