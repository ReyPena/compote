#!/usr/bin/env bash
#
# build-android.sh — build the SIGNED `full` release APK for Compote's beta channel.
#
# BETA distribution is the `full` flavor release APK (carries the SMS capability) attached
# to a GitHub Release for sideloading. The `play` flavor is a separate, SMS-free build for a
# possible future Play Store submission and is NOT produced here (see docs/RELEASE.md).
#
# Signing credentials live in a gitignored `keystore.properties` (SF-7) at either the repo
# root or the android/ module dir — NEVER in VCS. This script fails fast with a clear message
# if that file is missing rather than silently emitting an unsigned APK.
#
# Usage:
#   tools/release/build-android.sh
#
# Nothing secret is read from tracked files; keystore.properties is gitignored.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ANDROID_DIR="$REPO_ROOT/android"

# keystore.properties may live at the repo root or inside android/ (both are gitignored and
# both are honored by app/build.gradle.kts). Require at least one before building.
KEYSTORE_ROOT="$REPO_ROOT/keystore.properties"
KEYSTORE_MODULE="$ANDROID_DIR/keystore.properties"
if [ ! -f "$KEYSTORE_ROOT" ] && [ ! -f "$KEYSTORE_MODULE" ]; then
  cat >&2 <<EOF
!! No keystore.properties found — the release APK would be UNSIGNED.

   You need to create a release keystore and a keystore.properties pointing at it:

   1. Generate a keystore (one-time):
        keytool -genkeypair -v \\
          -keystore compote-release.jks \\
          -alias compote \\
          -keyalg RSA -keysize 2048 -validity 10000 \\
          -storetype PKCS12

   2. Copy the template and fill in your four values + storeFile path:
        cp android/keystore.properties.example android/keystore.properties
        \$EDITOR android/keystore.properties

   Expected at either:
     $KEYSTORE_ROOT
     $KEYSTORE_MODULE

   Both paths are gitignored — never commit the keystore or its passwords.
EOF
  exit 1
fi

echo "==> Building signed full release APK (R8 minify + resource shrinking)…"
( cd "$ANDROID_DIR" && ./gradlew :app:assembleFullRelease )

APK="$ANDROID_DIR/app/build/outputs/apk/full/release/app-full-release.apk"
if [ ! -f "$APK" ]; then
  echo "!! Expected APK not found at $APK" >&2
  exit 1
fi

SIZE="$(du -h "$APK" | cut -f1)"
echo ""
echo "Done. Upload this signed 'full' APK to the GitHub Release:"
echo "  $APK  ($SIZE)"
