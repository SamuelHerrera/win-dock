#!/bin/bash
# Build WinDock and sign it with the local "WinDock Local Signing" certificate
# (login keychain), so macOS keeps its Accessibility permission across rebuilds.
# Usage: ./build-local.sh [--restart]
set -euo pipefail
cd "$(dirname "$0")"

IDENTITY="WinDock Local Signing"
APP="build/Build/Products/Release/WinDock.app"

xcodebuild -scheme WinDock -configuration Release -derivedDataPath build -quiet \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= 2>&1 | grep -E ' error:' && exit 1 || true

codesign --force --sign "$IDENTITY" \
  --preserve-metadata=identifier,entitlements,flags "$APP"
codesign --verify --strict "$APP"
echo "Built and signed: $APP"

if [[ "${1:-}" == "--restart" ]]; then
  pid=$(pgrep -f 'Release/WinDock\.app/Contents/MacOS/WinDock' || true)
  [[ -n "$pid" ]] && kill $pid && sleep 2
  open "$APP"
  echo "WinDock restarted"
fi
