#!/usr/bin/env bash
#
# package-macos.sh — build, (ad-hoc or Developer ID) sign, zip, and optionally
# notarize + staple the Compote macOS app for a GitHub Release upload.
#
# BETA distribution is a notarized .app inside a .zip attached to a GitHub Release;
# the in-app "Check for Updates" (see UpdateChecker.swift) points users back at the
# repo's releases/latest. No App Store, no Sparkle appcast, no CI dependency.
#
# Usage:
#   tools/release/package-macos.sh                 # build + ad-hoc sign + zip (local/dev)
#   NOTARIZE=1 tools/release/package-macos.sh       # + Developer ID sign, notarize, staple
#
# Environment (only needed when NOTARIZE=1):
#   DEV_ID_APP      "Developer ID Application: Your Name (TEAMID)"  (from `security find-identity -v -p codesigning`)
#   NOTARY_PROFILE  a notarytool keychain profile name you created once with:
#                     xcrun notarytool store-credentials NOTARY_PROFILE \
#                       --apple-id you@example.com --team-id TEAMID --password <app-specific-pw>
#
# Nothing secret is read from the repo; secrets live in the login keychain only.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROJECT="$REPO_ROOT/macos/Compote/Compote.xcodeproj"
SCHEME="Compote"
CONFIG="Release"
BUILD_DIR="$REPO_ROOT/build/macos"
ENTITLEMENTS="$REPO_ROOT/macos/Compote/Compote.entitlements"

echo "==> Building $SCHEME ($CONFIG)…"
xcodebuild -scheme "$SCHEME" -project "$PROJECT" -configuration "$CONFIG" \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  build

APP="$BUILD_DIR/DerivedData/Build/Products/$CONFIG/Compote.app"
[ -d "$APP" ] || { echo "!! Built app not found at $APP"; exit 1; }

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ZIP="$BUILD_DIR/Compote-$VERSION.zip"

if [ "${NOTARIZE:-0}" = "1" ]; then
  : "${DEV_ID_APP:?Set DEV_ID_APP to your 'Developer ID Application: …' identity}"
  : "${NOTARY_PROFILE:?Set NOTARY_PROFILE to your notarytool keychain profile}"

  echo "==> Re-signing with Developer ID + hardened runtime (strips get-task-allow)…"
  # --options runtime = hardened runtime (already on in the Xcode build too);
  # signing against Compote.entitlements — which does NOT contain get-task-allow —
  # produces a notarization-ready binary. --deep re-signs nested code (none today,
  # but future-proof), --timestamp is required by the notary service.
  codesign --force --deep --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS" \
    --sign "$DEV_ID_APP" "$APP"
  codesign --verify --strict --verbose=2 "$APP"

  echo "==> Zipping (ditto preserves the app-bundle symlinks/structure)…"
  /usr/bin/ditto -c -k --keepParent "$APP" "$ZIP"

  echo "==> Submitting to Apple notary service (waits for the result)…"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait

  echo "==> Stapling the notarization ticket to the .app, then re-zipping…"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  rm -f "$ZIP"
  /usr/bin/ditto -c -k --keepParent "$APP" "$ZIP"
  spctl --assess --type execute --verbose=4 "$APP" || true   # Gatekeeper preview
else
  echo "==> Ad-hoc signed local build (hardened runtime already enabled by Xcode)."
  echo "    (Set NOTARIZE=1 with DEV_ID_APP + NOTARY_PROFILE for a distributable, notarized artifact.)"
  echo "==> Zipping with ditto (preserves symlinks/bundle structure)…"
  /usr/bin/ditto -c -k --keepParent "$APP" "$ZIP"
fi

echo ""
echo "Done. Upload this to the GitHub Release:"
echo "  $ZIP"
