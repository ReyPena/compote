# Compote — Release Guide

End-to-end steps to cut a **v1 beta** release of Compote. The beta ships **via GitHub
Releases** (free during beta, paid at GA): a signed Android `full` APK for sideloading and a
notarized macOS `.app` inside a `.zip`. No Play Store / App Store submission is required for
beta, but nothing here forecloses it.

Both platforms must report the **same version string**. For the first beta that is:

| | Android | macOS |
|---|---|---|
| Version string | `versionName = "1.0.0-beta.1"` | `MARKETING_VERSION = 1.0.0-beta.1` (`CFBundleShortVersionString`) |
| Build number | `versionCode = 1` | `CURRENT_PROJECT_VERSION = 1` (`CFBundleVersion`) |

---

## 1. Versioning (bump BOTH platforms to the same string)

Bump these together for every release; the two apps must always advertise the same
marketing version.

- **Android** — `android/app/build.gradle.kts`, `defaultConfig`:
  - `versionName` — the human string shown in About (e.g. `1.0.0-beta.2`).
  - `versionCode` — a **monotonically increasing integer**; bump on every distributed build
    so an update installs over an older one.
- **macOS** — `macos/Compote/Compote.xcodeproj/project.pbxproj`, in **both** the Debug and
  Release `XCBuildConfiguration` blocks:
  - `MARKETING_VERSION` — must equal the Android `versionName`. Surfaced via
    `CFBundleShortVersionString` (`macos/Compote/Info.plist`) and shown in the About screen
    (`AppState.versionDisplay`).
  - `CURRENT_PROJECT_VERSION` — the build number (`CFBundleVersion`).

The About screen on each platform reads the version from the bundle at runtime (never
hardcoded in code), so bumping the values above is sufficient.

> Note on the pre-release suffix: the macOS updater's `SemanticVersion.parse`
> (`UpdateChecker.swift`) drops any `-beta.N` / `+meta` suffix for its newer/older
> comparison, so `1.0.0-beta.1` compares as `1.0.0`. Keep that in mind when tagging (see
> §4 Updater).

---

## 2. Android release

### 2.1 Keystore generation (one-time)

Generate an RSA-2048 release keystore (see also `android/keystore.properties.example`):

```sh
keytool -genkeypair -v \
  -keystore compote-release.jks \
  -alias compote \
  -keyalg RSA -keysize 2048 -validity 10000 \
  -storetype PKCS12
```

Store the `.jks` **outside** version control (or at a gitignored path). Never commit it.

### 2.2 `keystore.properties` setup

Copy the template and fill in the four keys + the absolute `storeFile` path:

```sh
cp android/keystore.properties.example android/keystore.properties
$EDITOR android/keystore.properties
```

```properties
storeFile=/absolute/path/to/compote-release.jks
storePassword=…
keyAlias=compote
keyPassword=…
```

`keystore.properties` may live at the **repo root** or in the **`android/`** module dir —
both are honored by `app/build.gradle.kts` and both are gitignored (`.gitignore`:
`keystore.properties`, `*.keystore`). When the file is absent the `release` build type is
produced **unsigned** (so CI and fresh clones still assemble); a released APK MUST be signed.

### 2.3 Build the signed APK

```sh
tools/release/build-android.sh
```

The script fails fast with a clear "create keystore.properties (see the example) and a
keystore" message if no `keystore.properties` is present, then runs
`./gradlew :app:assembleFullRelease` and prints the output path + size. Output:

```
android/app/build/outputs/apk/full/release/app-full-release.apk
```

R8 minify + resource shrinking are on for `release`; `proguard-rules.pro` keeps
protobuf-lite, BouncyCastle, and reflection-used classes.

### 2.4 Which artifact ships (flavors)

Two product flavors gate Google-Play-restricted features (`PROTOCOL.md §8.9`):

- **`full`** — the sideload / **GitHub beta artifact**. Carries
  `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` (`src/full/AndroidManifest.xml`) and the SMS code, so
  the Messages capability works. **This is the APK you upload to the GitHub Release.**
- **`play`** — an SMS-free build for a *possible future* Play Store submission. Google Play
  policy heavily restricts SMS permissions, so the SMS-bearing `full` flavor is **not**
  Play-eligible; that is the whole reason the SMS capability lives only in `full`. There is
  no Play build in the beta pipeline — the beta is GitHub sideload only.

### 2.5 SMS gate (`verifyPlayHasNoSms`)

A build gate (`VerifyNoSmsTask` in `app/build.gradle.kts`, SF-5) asserts the **`play`**
flavor's merged manifest contains **zero** SMS permissions and no `SmsReceiver`, on release
variants too. It is wired onto `check`, and you can run it directly:

```sh
cd android && ./gradlew :app:verifyPlayReleaseHasNoSms
```

If a future edit ever leaks an SMS entry into `src/main` (shared) instead of `src/full`,
this fails the build. SMS entries belong in `src/full` ONLY.

---

## 3. macOS release

### 3.1 Developer ID + notarytool credentials (one-time)

For a distributable, notarized build you need an Apple **Developer ID Application**
certificate in your login keychain and a `notarytool` keychain profile:

```sh
# find your Developer ID Application identity:
security find-identity -v -p codesigning

# store notarization credentials once (uses an app-specific password):
xcrun notarytool store-credentials NOTARY_PROFILE \
  --apple-id you@example.com --team-id TEAMID --password <app-specific-pw>
```

Secrets live only in the login keychain — nothing is read from the repo.

### 3.2 Package the app

```sh
# local/dev: build + ad-hoc sign + zip (NOT distributable, but runs locally)
tools/release/package-macos.sh

# release: Developer ID sign + notarize + staple + zip (the GitHub artifact)
NOTARIZE=1 DEV_ID_APP="Developer ID Application: Your Name (TEAMID)" \
  NOTARY_PROFILE=NOTARY_PROFILE tools/release/package-macos.sh
```

`package-macos.sh` builds the Release configuration, then:

- **Ad-hoc (default)** — hardened runtime is already enabled by the Xcode build; the app is
  ad-hoc signed and zipped for local testing only. Identity persistence already handles the
  ad-hoc case.
- **`NOTARIZE=1`** — re-signs with Developer ID + **hardened runtime** (`--options runtime`,
  `--timestamp`) against `macos/Compote/Compote.entitlements` (which does **not** contain
  `get-task-allow`, so the binary is notarization-ready; the entitlements include the
  Downloads read-write access), zips with `ditto`, submits to Apple's notary service
  (`notarytool submit --wait`), then **staples** the ticket (`stapler staple` +
  `stapler validate`) and re-zips. A Gatekeeper preview (`spctl --assess`) is printed.

Output:

```
build/macos/Compote-<version>.zip
```

The **zipped `.app` is the GitHub artifact.** Confirm in the Release build that the
MenuBarExtra + Settings / About-with-version / Quit all work.

---

## 4. Updater

The in-app "Check for Updates" (`macos/Compote/Compote/UpdateChecker.swift`) queries the
public GitHub REST API `releases/latest`, reads the release's `tag_name`, and compares it to
the running bundle version. No Sparkle, no appcast, no third-party SDK.

- **Set the repo slug before the first release.** `UpdateConfig.repositorySlug` is currently
  the **placeholder** `compote-app/compote` (marked `TODO(release)` in the source). Replace
  it with the real GitHub `owner/repo` distribution slug — it is the ONLY line that changes.
  Until it points at the actual releases repo, "Check for Updates" resolves against the
  wrong repo.
- **Tag vs. version-string expectation.** The updater parses the release **tag** with
  `SemanticVersion.parse`, which tolerates a leading `v`, defaults missing components to `0`,
  and **strips any `-beta.N` / `+meta` suffix** for the newer/older decision. So:
  - Tag the GitHub Release `v1.0.0-beta.1` (or `1.0.0-beta.1`); the parser reads it as
    `1.0.0`.
  - Because the suffix is dropped, `1.0.0-beta.2` does **not** compare as newer than
    `1.0.0-beta.1`. To signal a newer beta build via the updater, bump a numeric component
    (e.g. `1.0.1` or `1.0.0` → `1.1.0`), not just the pre-release suffix.
  - `releases/latest` returns the most recent **non-prerelease** release. If you publish
    betas as GitHub *pre-releases*, `releases/latest` will skip them; either publish beta
    builds as full (non-prerelease) releases, or change the fetch to list `.../releases` and
    take element 0 (noted in `UpdateChecker.swift`).

---

## 5. GitHub Release

1. **Tag naming.** Use `v<version>` matching the reconciled version string, e.g.
   `v1.0.0-beta.1`. Keep the tag and both apps' version strings in lockstep.
2. **Artifacts to upload.**
   - Android: `app-full-release.apk` (the signed `full` APK from `build-android.sh`).
   - macOS: `Compote-<version>.zip` (the notarized, stapled `.app` from
     `NOTARIZE=1 package-macos.sh`).
3. **Beta channel notes.** Free during beta (paid at GA). Because the updater's
   `releases/latest` skips pre-releases, prefer publishing beta builds as **normal releases**
   (not marked "pre-release") so "Check for Updates" sees them — or adjust the fetch as noted
   in §4. Include install notes: Android users sideload the APK (`adb install -t` or on-device
   installer); macOS users unzip and move `Compote.app` to /Applications (Gatekeeper accepts
   the notarized, stapled build).

---

## Release checklist (quick)

- [ ] Bump `versionName`/`versionCode` (Android) and `MARKETING_VERSION`/
      `CURRENT_PROJECT_VERSION` in both pbxproj configs (macOS) — same version string.
- [ ] `UpdateConfig.repositorySlug` set to the real repo (no longer the placeholder).
- [ ] `keystore.properties` present; `tools/release/build-android.sh` produces a signed APK.
- [ ] `cd android && ./gradlew :app:verifyPlayReleaseHasNoSms` passes.
- [ ] `NOTARIZE=1 … tools/release/package-macos.sh` produces a notarized, stapled zip.
- [ ] GitHub Release tagged `v<version>`, both artifacts uploaded.
