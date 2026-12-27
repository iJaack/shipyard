#!/bin/zsh
# Puts a built Shipyard into an app bundle, unsigned.
# Usage: scripts/bundle.sh <debug|release> <path/to/Shipyard.app> [bundle id]
# BIN names another folder for the two built programs.
set -euo pipefail
cd "$(dirname "$0")/.."
config="$1" app="$2" bundle_id="${3:-org.danromero.shipyard}"
bin="${BIN:-.build/$config}" version="$(<VERSION)"
# macOS wants a number that only goes up, so 0.2.1 becomes 201.
IFS=. read -r major minor patch <<< "$version"
build=$((major * 10000 + minor * 100 + patch))

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Shipyard" "$app/Contents/MacOS/Shipyard"
cp "$bin/shipyard-cli" "$app/Contents/MacOS/shipyard-cli"

# The icon is an Icon Composer document. actool turns it into Assets.car and, for older systems, AppIcon.icns.
# actool (Xcode 27.3) resolves a relative .icon path against /, so pass it absolute.
xcrun actool "$PWD/Resources/AppIcon.icon" --compile "$app/Contents/Resources" \
  --app-icon AppIcon --platform macosx --minimum-deployment-target 15.0 \
  --output-partial-info-plist /dev/null >/dev/null

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Shipyard</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>Shipyard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST
