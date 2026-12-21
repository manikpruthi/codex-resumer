# Codex Resumer

A tiny macOS menu-bar app that continues your Codex chats automatically once a usage limit (5-hour or weekly) resets.

![Codex Resumer menu](docs/screenshots/menu.png)

## Features

- **Auto-resume after reset**: finds Codex chats whose last turn stopped with *"You've hit your usage limit"*, checks when Codex allows usage again, then opens each chat and sends your message (default `continue`).
- **Handles both windows**: Codex reports when usage is available again, including after an early reset.
- **Live usage in the menu**: 5-hour and weekly usage with their reset times, read from Codex's own `account/rateLimits/read` API.
- **Pick which chats resume**: every paused chat is ticked by default. Click a chat to change its selection. The menu tells you when all paused chats are skipped, and your choices persist across launches. Hold **⌥ Option** to swap each row for *Open in Codex*. **Resume Selected Now** attempts every selected paused chat, including ones that have reached their automatic retry limit.
- **Editable message**, **Launch at Login**, and an on/off toggle.
- **Lightweight**: one AppKit binary with no SwiftUI and no web views, 13–14 MB footprint at idle (measured, see [Performance](#performance)). The 60 s check is a single read-only SQLite query. `codex` itself runs only briefly, when a chat is paused or when you open the menu, and costs about 29 MB while it does.
- **Safe by design**: it never redeems rate-limit reset credits, never edits Codex's config, and opens Codex's databases read-only.

## Requirements

- macOS 13 or later (Apple silicon / `arm64`)
- The Codex desktop app (bundled in `/Applications/ChatGPT.app`) or the standalone `Codex.app`
- To build: Xcode Command Line Tools (`swiftc`)

## Install

### Option 1: DMG (local or GitHub Actions artifact)

1. Run `./package.sh`, or download the `codex-resumer-arm64-dmg` artifact from a manual **Build & Package (arm64)** run (see [docs/releasing.md](docs/releasing.md)).
2. Open `release/CodexResumer-<version>-arm64.dmg` (if downloaded from Actions, verify `SHA256SUMS.txt` with `shasum -a 256 -c SHA256SUMS.txt` first).
3. Drag **Codex Resumer** to **Applications** and launch it. Because builds are ad-hoc signed and not notarized, macOS Gatekeeper may require right-click → **Open** (or **System Settings → Privacy & Security → Open Anyway**) on first launch.

### Option 2: Build from source

```bash
./build.sh            # debug build (arm64)
./build.sh release    # optimized build (arm64)
open "$HOME/Library/Caches/CodexResumerBuild/Codex Resumer.app"
```

### Option 3: Test and package a DMG

```bash
./test.sh             # offline fixture tests + arm64 --dump smoke check
./package.sh          # → release/CodexResumer-<version>-arm64.dmg + SHA256SUMS.txt
```

## Permissions

| Permission | Why | How |
|---|---|---|
| Accessibility | Types the resume message into the Codex window and presses Return | Menu → **Grant Accessibility Access…**, or System Settings → Privacy & Security → Accessibility → enable **Codex Resumer** |

The app is ad-hoc signed, so macOS ties the Accessibility grant to that exact build. After rebuilding, remove the old entry and turn it on again.

## Usage

| Menu item | What it does |
|---|---|
| 5-hour / Weekly | Current usage and when each window resets |
| Paused chats (✓) | Chats stopped by a limit. Click to tick or untick for auto-resume. Hold ⌥ and click to open the chat in Codex |
| Resume Selected Now | Send the message to every ticked chat immediately |
| Auto-Resume After Reset | Turn automatic resuming on or off |
| Message… | Change the text that gets sent (default `continue`) |
| Launch at Login | Start with macOS |

The menu-bar icon is `↻` when nothing is waiting and `⏸` while ticked chats are waiting. Hover over it to see the resume time.

Diagnostics:

```bash
"/Applications/Codex Resumer.app/Contents/MacOS/CodexResumer" --dump
```

This prints usage, whether Codex allows ordinary usage, whether auto-resume is enabled, which paused chats are selected (✓), and the Accessibility state.

```bash
open -n -a "/Applications/Codex Resumer.app" --args --axdump /tmp/codex-ax.txt
```

This writes a read-only report of Codex's accessibility tree — windows, every text field, and which one the app would type into. It never focuses, clicks or types.

Every resume attempt logs what happened, including why it stopped, to `~/Library/Logs/CodexResumer.log`.

## How it works

1. **Detect** (every 60 s, and on wake): a read-only query on `~/.codex/thread_history_1.sqlite` finds threads whose most recent turn has `status = 'failed'` and `codexErrorInfo = usageLimitExceeded` (within the last 8 days, not archived). Titles come from `~/.codex/state_5.sqlite`. If Codex has removed a database’s write-ahead log after a checkpoint, the app queries a private copy. If a scan fails, the menu reports the read error and the next check retries.
2. **Check usage**: every 60 s while a selected chat is waiting, it calls `account/rateLimits/read` through a short-lived `codex app-server` process. A fresh response can trigger auto-resume even when the displayed reset estimate is still in the future.
3. **Confirm and resume**: it waits for Codex to explicitly allow ordinary usage. When usage is available, before each attempt it checks that the chat is still paused and selected. It opens `codex://threads/<id>`, asks Codex for its accessibility tree, waits for the chat to load, and types into the composer. A suggested prompt sitting in the composer is typed over rather than sent; Return is only pressed when the composer holds exactly the message. The menu reports success once Codex records the resume message in a new turn in the expected chat. Afterwards it switches back to the app you were using.

**Why GUI typing rather than an API call?** The desktop app runs its app-server over stdio, so no other process can connect to it. Every open chat also holds a writer lock in `~/.codex/thread-writer-locks/`, so a second `codex app-server` that tries to resume the thread fails with *"already has an active writer"*. Typing into the app is the one way to continue a chat that the desktop app is showing.

## Performance

Measured on 21 December 2026, Apple silicon, macOS 27.3, app idle in the menu bar with no paused chats.

| What | Cost |
|---|---|
| Codex Resumer, idle | 13–14 MB footprint (peak 14.1 MB) |
| Same, after 20 minutes idle | still 14 MB; `leaks` reports 0 leaked bytes |
| `codex app-server`, while the app reads usage | about 29 MB footprint (78 MB RSS), for a couple of seconds |
| Accessibility scan before typing (875–1,166 elements) | 0.03–0.04 s, a few MB, released afterwards |

Reproduce with:

```bash
pid="$(pgrep -f 'Codex Resumer.app/Contents/MacOS/CodexResumer')"
footprint "$pid"            # footprint by category
heap "$pid" -s | head -30   # live allocations by class
```

### Known limitations

- Resuming brings Codex to the front for a few seconds per chat. If you are typing at that moment, focus moves.
- Chats running in the **terminal** Codex CLI (TUI) are listed but can't be typed into. Resume those yourself.
- Each failed turn gets up to three automatic attempts, spaced at least 15 minutes apart per chat. It stays visible for a manual retry.
- The composer must be reachable. If Codex is showing a suggested prompt, the app types over it and presses Return only when the composer ends up holding exactly the message. If you had a real draft in the box, the message is appended and nothing is sent — clear the box and try again.
- This relies on Codex's local file layout (`thread_history_1.sqlite`, `state_5.sqlite`) and the `codex://threads/` link, which could change in a future Codex update.

## Project layout

```
codex-resumer/
├── .github/workflows/
│   └── build-and-package.yml  # manual workflow_dispatch build & DMG artifact (arm64)
├── Sources/
│   ├── Core.swift             # SQLite, rate-limit parsing, selection & retry policy
│   └── main.swift             # AppKit menu-bar UI, Accessibility typing & CLI flags
├── Tests/
│   ├── CodexResumerTests.swift # offline fixture tests
│   └── Fixtures/              # JSON rate-limit & SQLite session fixtures
├── Resources/Info.plist       # LSUIElement menu-bar app
├── docs/
│   ├── releasing.md           # manual Actions flow, artifact install & Mac-only checks
│   └── screenshots/menu.png   # rendered with --snapshot
├── AGENTS.md                  # agent rules and verification commands
├── build.sh                   # arm64 build + ad-hoc sign
├── test.sh                    # offline fixture tests + arm64 --dump smoke check
├── package.sh                 # release build → arm64 DMG + SHA256SUMS.txt in release/
└── README.md
```

## License

Copyright © 2026 Manik Pruthi. All rights reserved.
