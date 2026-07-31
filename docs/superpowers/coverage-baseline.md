# Compote code-coverage baseline

Measurement harness for the 80%-coverage test effort. All numbers below are **real**,
produced by the tools (JaCoCo / llvm-cov) on branch `feat/test-coverage`, not estimated.
Generated protobuf code is excluded from every denominator (see *Exclusions*).

Run everything with:

```bash
tools/coverage/report.sh            # both codebases, per-module LINE %
tools/coverage/report.sh --android-only
tools/coverage/report.sh --swift-only
```

## Baseline (LINE coverage)

| Codebase | Module | Line coverage | Covered/total lines | Prod files | Biggest untested areas |
|----------|--------|--------------:|--------------------:|-----------:|------------------------|
| Android (JaCoCo) | `:core:protocol` | **97.0%** | 32 / 33 | 1 (+82 gen, excl.) | only `FrameCodec.kt` (1 line missed); generated `gen/**` excluded |
| Android (JaCoCo) | `:core:transport` | **90.7%** | 587 / 647 | 14 | `FileTransfer.kt` (32 missed, 82%), `QrToken.kt` (12, 84%), `Pairing.kt` (8, 95%), `Tls.kt` (4, 84%) |
| Android (JaCoCo) | `:core:session` | **98.1%** | 53 / 54 | 5 | `DeviceRoster.kt` (1 missed) |
| Android (JaCoCo) | `:app` (fullDebug) | **34.0%** | 1550 / 4554 | 55 | see *App gaps* below |
| Android (JaCoCo) | **AGGREGATE** | **42.1%** | 2225 / 5288 | 75 | dominated by `:app` UI + Android-framework bridges |
| macOS (llvm-cov) | `CompoteProtocol` (hand-written) | **97.7%** | 42 / 43 | 1 (+`compote.pb.swift` gen, excl.) | only `FrameCodec.swift` (1 line missed) |
| macOS (llvm-cov) | `CompoteTransport` | **90.4%** | 1629 / 1802 | 16 | `FileTransfer.swift` (37 missed, 86%), `SecIdentityFactory.swift` (30, 81%), `TlsEndpoint.swift` (26, 83%), `BlockingNWFrameTransport.swift` (11, 69%) |
| macOS (Xcode) | `Compote` app target | **not measurable** | — | 55 | no XCTest bundle — see *Compote app target* |

### App gaps (`:app`, biggest by missed lines)

The `:app` 34% is dragged down by two categories the test effort should treat differently:

- **Compose UI screens** (hard to unit-test without Robolectric/instrumentation, deliberately not added):
  `pairing/PairingScreens.kt` (751 missed, 0.8%), `settings/FeaturesScreen.kt` (136, 13%),
  `pairing/QrScanner.kt` (108, 0%).
- **Android-framework bridges** (need Robolectric or instrumented tests):
  `session/SmsBridge.kt` (182 missed, 0%), `session/ContactsBridge.kt` (169, 0%),
  `session/PhotoBridge.kt` (131, 4%), `session/FileTransferBridge.kt` (107, 0%).
- **High-value pure-logic target:** `pairing/PairingViewModel.kt` — 693 missed lines at only **7.1%**,
  and it is plain Kotlin state logic (no Android framework in the hot path), so it is the single
  biggest coverage win available to unit tests without new test infrastructure.

### CompoteTransport gaps (macOS, biggest by missed lines)

`FileTransfer.swift` (37), `SecIdentityFactory.swift` (30), `TlsEndpoint.swift` (26),
`FramedConnection.swift` (19), `NetworkConnection.swift` (19), `Pairing.swift` (13).
`BlockingNWFrameTransport.swift` is the lowest %-covered file at 69.4% (11 missed).

## Compote app target (Xcode) — coverage limitation & proposal

The `Compote` app is an Xcode application target with **no XCTest bundle**. Its "tests" are
CLI self-test runners (`*SelfTest.swift`, e.g. `LoopbackSelfTest`), each gated on a launch flag:

```swift
guard CommandLine.arguments.contains("--loopback-selftest") else { return }
```

`CompoteApp` dispatches ~16 of these at startup, then the process exits. Because there is no
`com.apple.product-type.bundle.unit-test` target, `xcodebuild test -enableCodeCoverage YES`
fails immediately:

```
xcodebuild: error: Scheme Compote is not currently configured for the test action.
```

So the app target's ~55 Swift files (AppState, MessagesModel, ContactsModel, OnboardingModel,
PairingCoordinator, RememberedDeviceStore, IdentityStore, ListenerService, …) are **currently
unmeasured**. Options, in order of recommendation:

1. **Extract testable logic into a local SPM library target** (e.g. `CompoteAppCore`) that the app
   imports, and cover it with `swift test --enable-code-coverage` — identical to how
   `CompoteProtocol`/`CompoteTransport` are already measured (90–98%). This reuses the working
   `report.sh --swift-only` path with zero new coverage machinery. **Preferred** — the models
   (`AppState`, `*Model`, `*Store`, `PairingCoordinator`) are UI-agnostic and move cleanly.
2. **Add an XCTest unit-test target** to `Compote.xcodeproj` + a `Compote` scheme test action, then
   `xcodebuild test -scheme Compote -enableCodeCoverage YES -destination 'platform=macOS'` produces a
   `.xcresult`; extract with `xcrun xccov view --report --json`. Measures the app in place but adds
   Xcode-project test wiring the repo has so far avoided.
3. **Instrument the app binary manually**: build with `-profile-generate -profile-coverage-mapping`,
   run each `--*-selftest` flag, `llvm-profdata merge` the `.profraw`s, `llvm-cov report`. Gets a
   number today without moving code, but is bespoke and brittle; use only as a stopgap.

Recommendation: **option 1** — it keeps one coverage mechanism (`swift test`) for all of macOS and
lets the self-tests become real XCTest cases over the extracted library.

## How the harness is wired

### Android — JaCoCo (`android/build.gradle.kts` + `android/app/build.gradle.kts`)

- `android/build.gradle.kts` (new root convention) applies the `jacoco` plugin to every module
  (tool `0.8.13`), forces XML+HTML on every `JacocoReport`, wires each JVM module's auto-created
  `jacocoTestReport` to run `test` first (stripping generated code), and registers the repo-wide
  **`jacocoAggregateReport`** task that unions all four modules' exec data into
  `android/build/reports/jacoco/aggregate/`.
- `:app` defines its own `jacocoTestReport` (variant `fullDebug`) because AGP 9 does not create one
  and redirects the unit-test exec to
  `build/outputs/unit_test_code_coverage/fullDebugUnitTest/testFullDebugUnitTest.exec`.
- Test tasks: `test` for the three JVM modules, `testFullDebugUnitTest` for `:app`
  (the `full` flavor is the SMS/Messages superset; `play` is a strict subset).

Commands:

```bash
cd android
export JAVA_HOME="$(/usr/libexec/java_home -v 25)"
./gradlew jacocoAggregateReport            # all four modules, one report
./gradlew :core:transport:jacocoTestReport # a single JVM module
./gradlew :app:jacocoTestReport            # the Android app (fullDebug)
```

### macOS — llvm-cov (SPM)

```bash
cd macos/CompoteProtocol
swift test --enable-code-coverage
BIN=$(find .build -name CompoteProtocolPackageTests.xctest -type d | head -1)/Contents/MacOS/CompoteProtocolPackageTests
PROF=$(find .build -name default.profdata | head -1)
# CompoteTransport module:
xcrun llvm-cov report "$BIN" -instr-profile "$PROF" -ignore-filename-regex='\.build|Tests|Sources/CompoteProtocol'
# CompoteProtocol hand-written (excludes generated compote.pb.swift):
xcrun llvm-cov report "$BIN" -instr-profile "$PROF" -ignore-filename-regex='\.build|Tests|Generated|Sources/CompoteTransport'
```

## Exclusions (why they exist)

Generated protobuf gencode is not hand-written and the test effort will not target it, so it is
excluded from every denominator to keep the baseline meaningful:

- Android: `**/gen/**` (the 82 javalite classes in `:core:protocol`) plus `BuildConfig`, `R`,
  `Manifest`, `*_Factory*` — configured in `android/build.gradle.kts` (`coverageExcludes`) and the
  `:app` report.
- macOS: `Sources/CompoteProtocol/Generated/compote.pb.swift` (2976 lines) via the
  `-ignore-filename-regex` above.

Including the generated protobuf would report `:core:protocol` ≈ its raw ~30% and the Swift TOTAL at
34.8% — both artifacts of untested generated code, not of the hand-written surface under test.

## Toolchain used for this baseline

- JDK: Temurin 25.0.3 (`jvmToolchain(25)`); Gradle 9.3.0; AGP 9.0.1; JaCoCo 0.8.13.
- Swift 6.3.1 / Xcode 26.4.1; llvm-cov from `XcodeDefault.xctoolchain`.
- Android JVM modules use JUnit 5 (Jupiter); `:app` uses JUnit 4.13.2. The three JVM modules now also
  carry `junit:junit:4.13.2` + `junit-vintage-engine` so test authors can write JUnit 4 tests that
  actually run on the JUnit Platform (prefer JUnit 5 for new tests). No coroutines are used in any
  module, so `kotlinx-coroutines-test` was intentionally **not** added (deps kept minimal).
```
