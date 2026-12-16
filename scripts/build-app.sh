#!/usr/bin/env bash
# Builds ProximityLock.app into ./build.
#
#   ./scripts/build-app.sh              # build for this Mac
#   ./scripts/build-app.sh --install    # build and copy to /Applications, then launch
#
# Signing: ad-hoc by default. macOS ties the Accessibility permission to the
# signature, so with ad-hoc signing you must re-grant it after every rebuild.
# To avoid that, create a self-signed "Code Signing" certificate in Keychain
# Access (Certificate Assistant › Create a Certificate…) and run:
#   SIGN_IDENTITY="ProximityLock Dev" ./scripts/build-app.sh --install
set -euo pipefail

cd "$(dirname "$0")/.."
APP_NAME="ProximityLock"
APP="build/${APP_NAME}.app"
IDENTITY="${SIGN_IDENTITY:--}"

echo "▸ Building (release)…"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

echo "▸ Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp Support/Info.plist "$APP/Contents/Info.plist"

echo "▸ Signing (identity: ${IDENTITY})…"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
codesign --verify --verbose=1 "$APP"

if [[ "${1:-}" == "--install" ]]; then
  echo "▸ Installing to /Applications…"
  pkill -x "$APP_NAME" 2>/dev/null || true
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "$APP" /Applications/
  open "/Applications/${APP_NAME}.app"
fi

echo "✓ Done: $APP"
