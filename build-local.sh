#!/bin/bash
# Build WinDock, sign it with the local "WinDock Local Signing" certificate (login keychain)
# so macOS keeps its Accessibility permission across rebuilds, and install it to
# /Applications/WinDock.app, which is the copy that runs and starts at login.
# Usage: ./build-local.sh [--restart]
set -euo pipefail
cd "$(dirname "$0")"

IDENTITY="WinDock Local Signing"
BUILT="build/Build/Products/Release/WinDock.app"
INSTALLED="/Applications/WinDock.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

xcodebuild -scheme WinDock -configuration Release -derivedDataPath build -quiet \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= 2>&1 | grep -E ' error:' && exit 1 || true

codesign --force --sign "$IDENTITY" \
  --preserve-metadata=identifier,entitlements,flags "$BUILT"
codesign --verify --strict "$BUILT"

pid=$(pgrep -f 'WinDock\.app/Contents/MacOS/WinDock' || true)
if [[ -n "$pid" ]]; then
  kill $pid
  sleep 2
fi

rm -rf "$INSTALLED"
ditto "$BUILT" "$INSTALLED"
codesign --verify --strict "$INSTALLED"
# Keep Launch Services pointing at the installed copy, not the build folder.
"$LSREGISTER" -u "$BUILT" >/dev/null 2>&1 || true
"$LSREGISTER" -f "$INSTALLED" >/dev/null 2>&1 || true
echo "Built, signed and installed: $INSTALLED"

if [[ "${1:-}" == "--restart" || -n "$pid" ]]; then
  open "$INSTALLED"
  echo "WinDock started from $INSTALLED"
fi
