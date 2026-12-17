#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

ARCH="${CODEX_RESUMER_ARCH:-arm64}"
SDK="$(xcrun --show-sdk-path)"
MIN_MACOS="13.0"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

chmod +x Tests/Fixtures/mock_codex_app_server.sh

echo "Compiling offline unit/fixture tests ($ARCH-apple-macos$MIN_MACOS)…"
swiftc -swift-version 5 -sdk "$SDK" -target "$ARCH-apple-macos$MIN_MACOS" -parse-as-library \
    Sources/Core.swift Tests/CodexResumerTests.swift \
    -o "$WORK_DIR/CodexResumerTests" -framework Foundation -lsqlite3

echo "Running offline unit/fixture tests…"
CODEX_RESUMER_FIXTURES_DIR="$PWD/Tests/Fixtures" "$WORK_DIR/CodexResumerTests"

echo "Building app ($ARCH) into temporary build dir…"
BUILD_OUT="$WORK_DIR/build"
CODEX_RESUMER_BUILD_DIR="$BUILD_OUT" ./build.sh release

APP_BUNDLE="$BUILD_OUT/Codex Resumer.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/CodexResumer"

echo "Verifying arm64 architecture and code signature…"
ARCHS="$(lipo -archs "$APP_BIN")"
if [ "$ARCHS" != "$ARCH" ]; then
    echo "Expected single arch '$ARCH', got '$ARCHS'" >&2
    exit 1
fi
codesign --verify --strict --verbose=2 "$APP_BUNDLE"

echo "Running offline --dump smoke check (no live Codex)…"
FIXTURE_CODEX_HOME="$WORK_DIR/codex_home"
mkdir -p "$FIXTURE_CODEX_HOME"
NOW_EPOCH="$(date +%s)"
sed "s/__NOW__/$NOW_EPOCH/g" Tests/Fixtures/thread_history.sql | sqlite3 "$FIXTURE_CODEX_HOME/thread_history_1.sqlite"
sqlite3 "$FIXTURE_CODEX_HOME/state_5.sqlite" < Tests/Fixtures/state.sql

DUMP_OUT="$(
    CODEX_HOME="$FIXTURE_CODEX_HOME" \
    CODEX_RESUMER_CODEX_BIN="$PWD/Tests/Fixtures/mock_codex_app_server.sh" \
    CODEX_RESUMER_MOCK_FIXTURE="$PWD/Tests/Fixtures/rate_limits_both_exhausted.json" \
    "$APP_BIN" --dump
)"
printf '%s\n' "$DUMP_OUT"

printf '%s\n' "$DUMP_OUT" | grep -q "5-hour: 100% used"
printf '%s\n' "$DUMP_OUT" | grep -q "Weekly: 100% used"
printf '%s\n' "$DUMP_OUT" | grep -q "Ordinary usage allowed: true"
printf '%s\n' "$DUMP_OUT" | grep -q "Fix parser  \[thread-alpha\]"
printf '%s\n' "$DUMP_OUT" | grep -q "Fallback Title Beta  \[thread-beta\]"
printf '%s\n' "$DUMP_OUT" | grep -q "thread-gamma  \[thread-gamma\]"
if printf '%s\n' "$DUMP_OUT" | grep -qE "thread-(recovered|other-err|archived|stale)"; then
    echo "Unexpected excluded thread appeared in --dump output" >&2
    exit 1
fi

echo "All offline checks passed."
