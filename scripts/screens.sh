#!/bin/zsh
# Saves a picture of every screen from sample data, light and dark: scripts/screens.sh <folder> [scene…]
# A few run at once, each in its own copy of the app, and none comes to the front.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:A}"; shift
scenes=("$@")
[[ $# -gt 0 ]] || scenes=(welcome welcome-key setup setup-key setup-ready setup-reading setup-none
  ready testing upload-waiting upload review failed unwatched-moved live nothing offline dryrun confirm how jobs simulators
  settings-general settings-accounts settings-notifications settings-commandLine)
export SDKROOT=macosx
swift build | tail -1
mkdir -p "$out"
app="$out/Shipyard Demo.app"
scripts/bundle.sh debug "$app" org.danromero.shipyard.demo
codesign --force --deep --sign - "$app" 2>/dev/null
shoot() {
  local scene=$1 look=$2 width=$3 name="$1-$2-$3"
  SHIPYARD_DEMO=$scene SHIPYARD_APPEARANCE=$look SHIPYARD_WIDTH=$width SHIPYARD_QUIT_AFTER=15 \
    SHIPYARD_SNAPSHOT="$out/$name.png" "$app/Contents/MacOS/Shipyard" -ApplePersistenceIgnoreState YES >/dev/null 2>&1
  [[ -f "$out/$name.png" ]] || echo "failed: $name"
}
for scene in $scenes; do
  for size in "light 1120" "dark 1120" "light 860"; do
    shoot $scene ${=size} &
    while (( ${#jobstates} >= 4 )); do sleep 0.2; done
  done
done
wait
rm -rf "$app"
ls "$out"/*.png | wc -l
