# Plan: Release-prep (v1 beta build hardening + distribution)

**Branch:** `feat/release-prep` (off `main`, after the security-review merges). Last engineering step before the
MANUAL TEST PLAN. Goal: both apps build as installable, signed, minified, correctly-branded artifacts suitable
for the v1 **beta via GitHub** (free-in-beta, paid at GA — no store submission required for beta, but don't
foreclose it).

## Task 1 — App icon + brand assets (both platforms)
- Design a Compote app icon (neutral frosted-glass identity; a mark that reads at 16px and 1024px). Generate the
  full icon sets: Android adaptive icon (`ic_launcher` foreground/background + monochrome for themed icons,
  mipmap densities) and macOS `AppIcon.appiconset` (all required sizes incl. 1024). Wire them in
  (`AndroidManifest` `android:icon`/`roundIcon`, `Assets.xcassets`). Menu-bar template image for the
  MenuBarExtra (monochrome, renders in light/dark). Keep it tasteful; use the ui-ux skill if helpful.
- Set the app display name "Compote" consistently; confirm the version/build strings (About shows version).

## Task 2 — Android release build (R8/minify + flavor manifest gating + signing)
- Enable R8 minify + resource shrinking for `release`; add `proguard-rules.pro` keeping protobuf-lite,
  BouncyCastle, and any reflection-used classes; verify `assembleFullRelease` + `assemblePlayRelease` run and the
  app works (no missing-keep crashes) — smoke on emulator-5554.
- Confirm the SMS flavor gate holds in RELEASE too (the SF-5 assertion runs on release variants): `playRelease`
  merged manifest = zero SMS perms.
- Release signing: a documented keystore flow via `keystore.properties` (gitignored) — DON'T commit keys; the
  build reads them if present, falls back to unsigned/debug for CI. Document how the user generates + points to
  their keystore. Produce a signed `full` release APK (the sideload/GitHub artifact) — this is the beta channel.
- Version code/name wired; `minSdk`/`targetSdk` confirmed current.

## Task 3 — macOS release build (signing + notarization + updater + distribution)
- Release configuration builds a `.app`; document the Developer ID signing + notarization flow (hardened
  runtime, entitlements incl. the Downloads read-write already added; `notarytool` steps) — scripted where
  possible, with a fallback to ad-hoc signing for local/dev (identity persistence already handles ad-hoc).
- An in-app **updater** appropriate for GitHub distribution: Sparkle (check its license — Sparkle is MIT, OK; NO
  GPL) OR a minimal "check GitHub Releases for a newer version → open the download" flow if we want zero deps.
  Recommend the lightweight GitHub-releases check for beta to avoid a heavy dependency; wire the About/Settings
  "Check for updates". Document the appcast/release-tag expectation.
- Produce a signed (or documented-to-sign) `.app` + a zip/dmg packaging step. Confirm the MenuBarExtra +
  Settings/About-with-version/Quit all work in the release build.

## Task 4 — Build/release scripts + docs + review + merge
- A `tools/release/` script (or Makefile targets) that builds both artifacts reproducibly (Android signed full
  APK; macOS signed+zipped app) reading secrets from gitignored files, with clear "you need X" errors.
- A `docs/RELEASE.md` documenting the whole flow (keystore/cert setup, build commands, notarization, GitHub
  release upload, versioning).
- architect review: no secrets committed; minify doesn't break protobuf/BC/reflection; SMS gate holds in release;
  signing/notarization documented + reproducible; updater has no copyleft; both artifacts install + run. Merge
  `--no-ff`. **After this: the MANUAL TEST PLAN + CHECKLIST (final deliverable).**

## Out of scope
Play Store / App Store submission (beta is GitHub sideload + notarized .app); CI/CD pipeline (document manual
steps; a GH Actions workflow is a nice-to-have follow-up); paid-tier licensing/entitlement enforcement (GA, not
beta); auto-update delta packaging.
