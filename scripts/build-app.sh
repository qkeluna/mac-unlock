#!/usr/bin/env bash
# Builds ProximityLock.app into ./build.
#
#   ./scripts/build-app.sh              # build for this Mac
#   ./scripts/build-app.sh --install    # build, copy to /Applications, relaunch
#
# Signing: macOS ties the Accessibility permission (needed for auto-unlock) to
# the app's code signature. With ad-hoc signing every rebuild looks like a new
# app and the permission silently stops working. Run once:
#   ./scripts/create-signing-identity.sh
# and this script will use that stable identity automatically.
# You can also pass any identity: SIGN_IDENTITY="Apple Development: …" ./scripts/build-app.sh
set -euo pipefail

cd "$(dirname "$0")/.."
APP_NAME="ProximityLock"
APP="build/${APP_NAME}.app"
DEFAULT_IDENTITY="ProximityLock Self-Signed"

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$SIGN_IDENTITY"
elif security find-certificate -c "$DEFAULT_IDENTITY" >/dev/null 2>&1; then
  IDENTITY="$DEFAULT_IDENTITY"
else
  IDENTITY="-"
  echo "⚠︎ Signing ad-hoc. Auto-unlock's Accessibility permission will need to be"
  echo "  re-granted after each rebuild. Run ./scripts/create-signing-identity.sh once to fix."
fi

echo "▸ Building (release)…"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

echo "▸ Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Support/MenuBarIcons/*.png "$APP/Contents/Resources/"

echo "▸ Signing (identity: ${IDENTITY})…"
codesign --force --sign "$IDENTITY" --identifier dev.personal.ProximityLock --timestamp=none "$APP"
codesign --verify --verbose=1 "$APP"

if [[ "${1:-}" == "--install" ]]; then
  echo "▸ Installing to /Applications…"
  # Quit the running copy and wait until it has really exited: opening the app
  # while the old process is still shutting down fails with LaunchServices
  # error -600 (procNotFound).
  if pgrep -x "$APP_NAME" >/dev/null; then
    pkill -x "$APP_NAME" || true
    for _ in $(seq 1 50); do pgrep -x "$APP_NAME" >/dev/null || break; sleep 0.1; done
    pkill -9 -x "$APP_NAME" 2>/dev/null || true
  fi
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "$APP" /Applications/
  # Tell LaunchServices about the new bundle before opening it.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "/Applications/${APP_NAME}.app" >/dev/null 2>&1 || true
  for attempt in 1 2 3; do
    open "/Applications/${APP_NAME}.app" 2>/dev/null && break
    [[ $attempt == 3 ]] && { echo "⚠︎ Couldn't launch automatically. Run: open /Applications/${APP_NAME}.app"; break; }
    sleep 1
  done
fi

echo "✓ Done: $APP"
