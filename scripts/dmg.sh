#!/bin/zsh
# Builds, signs and packs Shipyard as a disk image people can download. Uploads nothing except to Apple's notary.
# Usage: scripts/dmg.sh [out folder, default dist]
#   NOTARY_KEY      an App Store Connect team key (AuthKey_<key ID>.p8), with its issuer ID in NOTARY_ISSUER.
#   NOTARY_PROFILE  or a login saved with `xcrun notarytool store-credentials`. With neither, the image is signed, named
#                   Shipyard-unnotarized.dmg, and macOS warns when it's opened from a download.
#   SIGN_IDENTITY   a certificate name, when this Mac has more than one Developer ID Application certificate.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${${1:-dist}:A}"
login=() # notarytool's sign-in flags; empty means don't notarize
fail() { echo "$1" >&2; exit 1; }

[[ -z "$(git status --porcelain)" ]] || fail "Commit your changes first, so the image matches a commit."
identities=("${(@f)$(security find-identity -v -p codesigning | sed -nE 's/.*"(Developer ID Application: .*)"/\1/p' | sort -u)}")
identity="${SIGN_IDENTITY:-${identities[1]}}"
[[ -n "$identity" ]] || fail "No Developer ID Application certificate. Make one in Xcode → Settings → Apple Accounts → Manage Certificates."
[[ -n "${SIGN_IDENTITY:-}" || ${#identities} -eq 1 ]] || fail "More than one Developer ID certificate. Name one in SIGN_IDENTITY."
if [[ -n "${NOTARY_KEY:-}" ]]; then
  [[ -f "$NOTARY_KEY" && -n "${NOTARY_ISSUER:-}" ]] || fail "NOTARY_KEY needs a key file, and its issuer ID in NOTARY_ISSUER."
  keyID="${${NOTARY_KEY:t:r}#AuthKey_}"
  login=(--key "$NOTARY_KEY" --key-id "$keyID" --issuer "$NOTARY_ISSUER")
elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
  login=(--keychain-profile "$NOTARY_PROFILE")
fi
(( ! $#login )) || xcrun notarytool history "${login[@]}" >/dev/null || fail "Apple's notary didn't accept that sign-in."

export SDKROOT=macosx
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
echo "Testing, and building for Apple silicon and Intel" # separate build folders, so all three run at once
swift test >"$work/tests.log" 2>&1 & tests=$!
typeset -A builds
for arch in arm64 x86_64; do
  swift build -c release --triple "$arch-apple-macosx15.0" --scratch-path ".build/dmg-$arch" >"$work/$arch.log" 2>&1 &
  pid=$!
  builds[$arch]=$pid # zsh stores a literal "$!" here
done
failed=()
wait $tests || { tail -30 "$work/tests.log"; failed+=("Tests failed."); }
for arch in arm64 x86_64; do
  wait "${builds[$arch]}" || { tail -30 "$work/$arch.log"; failed+=("The $arch build failed."); }
done
(( ! $#failed )) || fail "${(j: :)failed}"
grep -E 'Test run with' "$work/tests.log" || true
mkdir "$work/bin"
for name in Shipyard shipyard-cli; do
  lipo -create .build/dmg-{arm64,x86_64}/release/$name -output "$work/bin/$name"
  strip -S -x "$work/bin/$name" # debug symbols name folders on this Mac
done

app="$work/image/Shipyard.app"
mkdir "$work/image"
BIN="$work/bin" scripts/bundle.sh release "$app"
echo "Signing"
for item in "$app/Contents/MacOS/shipyard-cli" "$app"; do
  codesign --force --options runtime --timestamp --sign "$identity" "$item"
done
codesign --verify --deep --strict "$app"
! grep -rqaF "$HOME" "$app" || fail "The app contains this Mac's home folder path."

notarize() { # Fails with Apple's reasons unless the answer is Accepted.
  xcrun notarytool submit "$1" "${login[@]}" --wait --output-format json >"$work/notary.json" || true
  [[ "$(plutil -extract status raw "$work/notary.json" 2>/dev/null)" == Accepted ]] && return
  xcrun notarytool log "$(plutil -extract id raw "$work/notary.json")" "${login[@]}" || cat "$work/notary.json"
  fail "Apple didn't accept ${1:t}."
}
if (( $#login )); then
  echo "Notarizing the app" # stapled before packing, so it opens offline once it's out of the image
  ditto -c -k --keepParent "$app" "$work/app.zip"
  notarize "$work/app.zip"
  xcrun stapler staple -q "$app"
fi

mkdir -p "$out"
dmg="$out/Shipyard.dmg"
(( $#login )) || dmg="$out/Shipyard-unnotarized.dmg"
rm -f "$dmg"
ln -s /Applications "$work/image/Applications"
hdiutil create -quiet -volname Shipyard -srcfolder "$work/image" -fs APFS -format ULFO "$dmg"
codesign --timestamp --sign "$identity" "$dmg"
if (( $#login )); then
  echo "Notarizing the image"
  notarize "$dmg"
  xcrun stapler staple -q "$dmg"
  spctl -a -t open --context context:primary-signature "$dmg"
fi
echo "$dmg"
echo "Shipyard $(<VERSION), $(git rev-parse --short HEAD), $(du -h "$dmg" | cut -f1 | tr -d ' ')"
shasum -a 256 "$dmg" | cut -d' ' -f1
