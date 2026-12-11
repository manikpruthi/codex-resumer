#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
APP_NAME="CodexResumer"
BUNDLE_NAME="Codex Resumer"
ARCH="${CODEX_RESUMER_ARCH:-arm64}"
BUILD_DIR="${CODEX_RESUMER_BUILD_DIR:-$HOME/Library/Caches/CodexResumerBuild}"
RELEASE_DIR="release"
APP="$BUILD_DIR/$BUNDLE_NAME.app"
DMG_NAME="$APP_NAME-$VERSION-$ARCH.dmg"

./build.sh release

rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/$BUNDLE_NAME.app"
ln -s /Applications "$STAGE/Applications"

if diskutil image create from --help 2>&1 | grep -q -- '--volumeName'; then
    diskutil image create from --format UDZO --volumeName "$BUNDLE_NAME" \
        "$STAGE" "$RELEASE_DIR/$DMG_NAME" >/dev/null
else
    hdiutil create -volname "$BUNDLE_NAME" -srcfolder "$STAGE" -ov -format UDZO \
        "$RELEASE_DIR/$DMG_NAME" >/dev/null
fi

(cd "$RELEASE_DIR" && shasum -a 256 "$DMG_NAME" > SHA256SUMS.txt)

touch "$RELEASE_DIR/.metadata_never_index"

echo "Packaged:"
ls -lh "$RELEASE_DIR"
cat "$RELEASE_DIR/SHA256SUMS.txt"
