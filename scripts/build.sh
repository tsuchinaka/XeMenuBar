#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/build/XeMenuBar.app"

cd "$ROOT_DIR"
swift build -c release

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$ROOT_DIR/.build/release/XeMenuBar" "$APP_BUNDLE/Contents/MacOS/XeMenuBar"
cp "$ROOT_DIR/Support/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# Copy SwiftPM resource bundle if non-empty assets exist
RES_BUNDLE="$(find "$ROOT_DIR/.build" -maxdepth 4 -type d -name 'XeMenuBar_XeMenuBar.bundle' | head -n 1 || true)"
if [[ -n "$RES_BUNDLE" ]]; then
  cp -R "$RES_BUNDLE" "$APP_BUNDLE/Contents/Resources/"
fi

codesign --force --deep --sign - "$APP_BUNDLE"
echo "Built: $APP_BUNDLE"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x XeMenuBar 2>/dev/null || true
  sleep 0.3
  rm -rf /Applications/XeMenuBar.app
  ditto "$APP_BUNDLE" /Applications/XeMenuBar.app
  codesign --verify --deep --strict /Applications/XeMenuBar.app
  open -a /Applications/XeMenuBar.app
  echo "Installed & launched: /Applications/XeMenuBar.app"
fi
