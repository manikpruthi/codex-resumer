#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="CodexResumer"
BUNDLE_NAME="Codex Resumer"
ARCH="${CODEX_RESUMER_ARCH:-arm64}"
BUILD_DIR="${CODEX_RESUMER_BUILD_DIR:-$HOME/Library/Caches/CodexResumerBuild}"
APP="$BUILD_DIR/$BUNDLE_NAME.app"
MODE="${1:-debug}"

SDK="$(xcrun --show-sdk-path)"
MIN_MACOS="13.0"

if [ "$MODE" = "release" ] || [ "$MODE" = "--release" ]; then
    OPTIMIZATION=(-O -whole-module-optimization)
else
    OPTIMIZATION=(-Onone -g)
fi

SOURCES=()
while IFS= read -r file; do SOURCES+=("$file"); done < <(find Sources -name '*.swift' | sort)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling ${#SOURCES[@]} Swift files for $ARCH-apple-macos$MIN_MACOS ($MODE)…"
swiftc -swift-version 5 -sdk "$SDK" -target "$ARCH-apple-macos$MIN_MACOS" "${OPTIMIZATION[@]}" \
    "${SOURCES[@]}" -o "$APP/Contents/MacOS/$APP_NAME" \
    -framework AppKit -framework ApplicationServices -framework ServiceManagement -lsqlite3

cp Resources/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

codesign --force --sign - "$APP"

touch "$BUILD_DIR/.metadata_never_index"
echo "Built $APP"
lipo -info "$APP/Contents/MacOS/$APP_NAME"
lipo -archs "$APP/Contents/MacOS/$APP_NAME"
