#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
# Plain xcrun can fall back to a broken Command Line Tools SDK; pin the macOS SDK of the selected Xcode.
export SDKROOT=macosx
swift build -c release
app="/Applications/Shipyard.app"
scripts/bundle.sh release "$app"
codesign --force --deep --sign - "$app"
touch "$app"
if [[ -d /opt/homebrew/bin && -w /opt/homebrew/bin ]]; then
  ln -sf "$app/Contents/MacOS/shipyard-cli" /opt/homebrew/bin/shipyard
  echo "Linked /opt/homebrew/bin/shipyard"
fi
echo "Installed $app"
