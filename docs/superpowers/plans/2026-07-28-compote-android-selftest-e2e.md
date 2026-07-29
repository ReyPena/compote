# Compote Android On-Device Self-Test + Maestro E2E Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give the Android app a first real, automatable end-to-end test: an on-device "self-test" screen that runs the actual protocol codec + session router + device-roster stack in-process and shows a deterministic result, plus a Maestro flow that launches the app on a real Android VM (`emulator-5554`), taps the button, and asserts the on-screen result — the first VM-verified UI e2e for the project.

**Architecture:** Builds directly on the merged de-risking spike (branch `feat/android-app`): AGP 9.0.1, Compose, `app.compote`, compileSdk 36, minSdk 26, `:app` already depending on `:core:protocol` and running on the emulator. This plan adds a `:core:session` dependency, a pure `SelfTest` engine (protocol `FrameCodec` round-trip + session `PacketRouter` routing + `DeviceRoster` state transitions), a Compose screen to trigger it with Maestro-stable labels, a JVM unit test (verifiable without a device), and a Maestro flow run on the local emulator.

**Tech Stack:** Kotlin, AGP 9.0.1 / Gradle 9.3.0 / JDK 25, Jetpack Compose (Material 3), JUnit (`:app` `testDebugUnitTest`), Maestro 2.7.0 (MCP, local device `emulator-5554`). Depends on `:core:protocol` (`FrameCodec`, `Envelope`/`Ping`) and `:core:session` (`PluginRegistry`/`PacketRouter`/`DeviceRoster`/`ConnectionState`).

**This is sub-project 4a of the app layer.** It deliberately excludes `:core:transport` (BouncyCastle-provider-on-Android is an unverified risk flagged by the spike — a separate follow-up will wire transport + verify TLS on-device). It also does not build real pairing/permissions UI — this is the minimal screen that proves the Android app + Maestro-on-VM pipeline works end to end.

## Global Constraints

- **Own protocol, not KDE Connect.** No KDE Connect code/identifiers. Clean-room.
- **Build on the spike's config verbatim** (branch `feat/android-app`): AGP 9.0.1, Compose, `applicationId`/`namespace` `app.compote`, compileSdk 36, minSdk 26, targetSdk 36. Do NOT re-apply the `org.jetbrains.kotlin.android` plugin (AGP 9.0+ has built-in Kotlin — it hard-fails). Do NOT add `:core:transport` in this sub-project.
- **No core-module changes.** The `:core:*` modules stay exactly as merged (the spike confirmed their JVM-25 bytecode dexes fine); this plan only touches `android/app` + a Maestro flow.
- **Android SDK access:** `emulator-5554` is booted (API 36). Use `export ANDROID_HOME="$HOME/Library/Android/sdk"` + PATH, and/or the git-ignored `android/local.properties` (`sdk.dir=...`) the spike created.
- **No GPL/copyleft deps.** protobuf-javalite (BSD-3) transitively; Compose/AndroidX (Apache-2.0). No new copyleft.
- **Maestro-targetable UI:** the self-test screen must render EXACT, stable strings Maestro asserts on — a heading `Compote Self-Test`, a button labeled `Run self-test`, and a result line that is exactly `SELF-TEST: PASS` on success (or `SELF-TEST: FAIL` on failure). Do not localize/vary these.

---

## File Structure

```
android/app/build.gradle.kts                                  # add implementation(project(":core:session"))
android/app/src/main/java/app/compote/SelfTest.kt             # pure self-test engine (protocol + session)
android/app/src/main/java/app/compote/MainActivity.kt         # replace spike UI with the self-test screen
android/app/src/test/java/app/compote/SelfTestTest.kt         # JVM unit test for SelfTest (no device)
.maestro/self-test.yaml                                       # Maestro e2e flow
```

---

### Task 1: `SelfTest` engine + JVM unit test

**Files:**
- Modify: `android/app/build.gradle.kts` (add `implementation(project(":core:session"))`)
- Create: `android/app/src/main/java/app/compote/SelfTest.kt`
- Test: `android/app/src/test/java/app/compote/SelfTestTest.kt`

**Interfaces:**
- Consumes: `app.compote.protocol.FrameCodec`, `app.compote.protocol.gen.{Envelope, Ping}` (`:core:protocol`); `app.compote.session.{Plugin, PluginContext, PluginRegistry, PacketRouter, DeviceRoster, ConnectionState}` (`:core:session`).
- Produces: `data class SelfTestResult(val passed: Boolean, val lines: List<String>)`; `object SelfTest { fun run(): SelfTestResult }` — runs three checks (codec round-trip, session routing, roster state machine) in-process and returns a deterministic pass/fail plus human-readable detail lines. `:app` must depend on both `:core:protocol` (already present) and `:core:session` (added here), since `:core:session` declares `:core:protocol` as `implementation` (non-transitive).

- [ ] **Step 1: Add the `:core:session` dependency**

Edit `android/app/build.gradle.kts` — in the `dependencies { }` block, add alongside the existing `implementation(project(":core:protocol"))`:
```kotlin
    implementation(project(":core:session"))
```

- [ ] **Step 2: Write the failing test**

`android/app/src/test/java/app/compote/SelfTestTest.kt`:
```kotlin
package app.compote

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SelfTestTest {
    @Test
    fun selfTestPassesAndReportsAllThreeChecks() {
        val result = SelfTest.run()
        assertTrue("self-test should pass; lines=${result.lines}", result.passed)
        // one line per check
        assertTrue(result.lines.any { it.startsWith("codec round-trip: OK") })
        assertTrue(result.lines.any { it.startsWith("session routing: OK") })
        assertTrue(result.lines.any { it.startsWith("roster state: CONNECTED") })
    }

    @Test
    fun resultIsDeterministic() {
        assertEquals(SelfTest.run().passed, SelfTest.run().passed)
    }
}
```

- [ ] **Step 3: Run test to verify it fails**

Run: `cd android && ./gradlew :app:testDebugUnitTest --tests 'app.compote.SelfTestTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: SelfTest".
(Set `ANDROID_HOME` / `android/local.properties` first if Gradle can't find the SDK.)

- [ ] **Step 4: Write the implementation**

`android/app/src/main/java/app/compote/SelfTest.kt`:
```kotlin
package app.compote

import app.compote.protocol.FrameCodec
import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import app.compote.session.ConnectionState
import app.compote.session.DeviceRoster
import app.compote.session.PacketRouter
import app.compote.session.Plugin
import app.compote.session.PluginContext
import app.compote.session.PluginRegistry

data class SelfTestResult(val passed: Boolean, val lines: List<String>)

/** Exercises the real protocol codec + session router + device roster in-process (no network/crypto). */
object SelfTest {
    fun run(): SelfTestResult {
        val lines = mutableListOf<String>()
        var ok = true

        // 1. Protocol codec round-trip (:core:protocol FrameCodec + protobuf)
        val env = Envelope.newBuilder()
            .setProtocolVersion(1)
            .setPing(Ping.newBuilder().setMessage("hello").build())
            .build()
        val decoded = FrameCodec.decode(FrameCodec.encode(env))
        val codecOk = decoded.ping.message == "hello"
        ok = ok && codecOk
        lines += "codec round-trip: ${if (codecOk) "OK" else "FAIL"}"

        // 2. Session routing (:core:session PacketRouter -> Plugin by body case)
        var routed: String? = null
        val plugin = object : Plugin {
            override val incomingCapabilities = setOf("compote.ping")
            override val outgoingCapabilities = setOf("compote.ping")
            override val handledBodyCases = setOf(Envelope.BodyCase.PING)
            override fun onEnvelope(envelope: Envelope, context: PluginContext) {
                routed = envelope.ping.message
            }
        }
        val registry = PluginRegistry().apply { register(plugin) }
        val ctx = object : PluginContext {
            override val deviceId = "self"
            override fun send(envelope: Envelope) {}
        }
        PacketRouter(registry).route(env, ctx)
        val routeOk = routed == "hello"
        ok = ok && routeOk
        lines += "session routing: ${if (routeOk) "OK" else "FAIL"}"
        lines += "capabilities: ${registry.incomingCapabilities}"

        // 3. Device roster + state machine (:core:session)
        val roster = DeviceRoster()
        roster.upsert("peer-1", displayName = "Test Peer")
        roster.updateState("peer-1", ConnectionState.PAIRING)
        val device = roster.updateState("peer-1", ConnectionState.CONNECTED)
        val rosterOk = device.state == ConnectionState.CONNECTED
        ok = ok && rosterOk
        lines += "roster state: ${device.state} (${if (rosterOk) "OK" else "FAIL"})"

        return SelfTestResult(ok, lines)
    }
}
```

- [ ] **Step 5: Run test to verify it passes**

Run: `cd android && ./gradlew :app:testDebugUnitTest --tests 'app.compote.SelfTestTest'; cd ..`
Expected: PASS (2 tests). This verifies the whole self-test on the JVM without needing the emulator.

- [ ] **Step 6: Commit**

```bash
git add android/app/build.gradle.kts \
        android/app/src/main/java/app/compote/SelfTest.kt \
        android/app/src/test/java/app/compote/SelfTestTest.kt
git commit -m "feat(app): on-device self-test engine (protocol codec + session routing + roster)"
```

---

### Task 2: Self-test Compose screen + on-device launch

**Files:**
- Modify: `android/app/src/main/java/app/compote/MainActivity.kt` (replace the spike's placeholder UI)

**Interfaces:**
- Consumes: `SelfTest`/`SelfTestResult` (Task 1).
- Produces: a Compose screen with a heading `Compote Self-Test`, a `Run self-test` button, and — after tapping — a result line that is EXACTLY `SELF-TEST: PASS` (or `SELF-TEST: FAIL`) plus the detail lines. These exact strings are the Maestro assertion targets (Task 3).

- [ ] **Step 1: Write the screen**

Replace `android/app/src/main/java/app/compote/MainActivity.kt` with:
```kotlin
package app.compote

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            MaterialTheme {
                Surface(modifier = Modifier.fillMaxSize()) {
                    SelfTestScreen()
                }
            }
        }
    }
}

@Composable
fun SelfTestScreen() {
    var result by remember { mutableStateOf<SelfTestResult?>(null) }
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(text = "Compote Self-Test", style = MaterialTheme.typography.headlineSmall)
        Button(onClick = { result = SelfTest.run() }) {
            Text("Run self-test")
        }
        result?.let { r ->
            Text(text = if (r.passed) "SELF-TEST: PASS" else "SELF-TEST: FAIL",
                 style = MaterialTheme.typography.titleMedium)
            r.lines.forEach { line -> Text(text = line) }
        }
    }
}
```

- [ ] **Step 2: Build, install, and launch on the emulator**

Run (set `ANDROID_HOME` first):
```bash
export ANDROID_HOME="$HOME/Library/Android/sdk"
export PATH="$PATH:$ANDROID_HOME/platform-tools"
cd android && ./gradlew :app:assembleDebug && cd ..
adb -s emulator-5554 install -r android/app/build/outputs/apk/debug/app-debug.apk
adb -s emulator-5554 shell am start -n app.compote/.MainActivity
```
Expected: `BUILD SUCCESSFUL`; `Success` install; activity starts. Then confirm it's resumed and rendered:
```bash
adb -s emulator-5554 shell dumpsys activity activities | grep -i compote
adb -s emulator-5554 exec-out screencap -p > /tmp/compote-selftest.png
```
Expected: `topResumedActivity=... app.compote/.MainActivity`; the screenshot shows the "Compote Self-Test" heading and the "Run self-test" button. (No Maestro yet — this step just confirms the screen renders on-device.)

- [ ] **Step 3: Commit**

```bash
git add android/app/src/main/java/app/compote/MainActivity.kt
git commit -m "feat(app): self-test screen with Maestro-stable labels"
```

---

### Task 3: Maestro e2e flow + run on the emulator (controller-run)

> This task is run by the CONTROLLER via the Maestro MCP (it needs the live `emulator-5554` device and the `mcp__maestro__run` tool), not a code subagent. The subagent contribution is authoring the flow file; the controller executes it and captures the result.

**Files:**
- Create: `.maestro/self-test.yaml`

**Interfaces:**
- Consumes: the installed `app.compote` app with the self-test screen (Tasks 1–2), running on `emulator-5554`.
- Produces: a passing Maestro flow proving the button-tap → `SELF-TEST: PASS` path on a real Android VM.

- [ ] **Step 1: Write the Maestro flow**

`.maestro/self-test.yaml`:
```yaml
appId: app.compote
---
- launchApp:
    clearState: true
- assertVisible: "Compote Self-Test"
- tapOn: "Run self-test"
- assertVisible: "SELF-TEST: PASS"
```

- [ ] **Step 2: Run the flow on the emulator (controller, via Maestro MCP)**

The controller runs the flow against `device_id: emulator-5554` using the Maestro MCP `run` tool (inline yaml or the file). Ensure the current debug APK (Task 2) is installed first.
Expected: the flow passes — `launchApp`, `Compote Self-Test` visible, tap `Run self-test`, `SELF-TEST: PASS` visible. If it fails, use `inspect_screen`/`take_screenshot` to diagnose (e.g., label text mismatch) and fix the screen or the flow, then re-run. Capture the passing run as the definition of done.

- [ ] **Step 3: Commit**

```bash
git add .maestro/self-test.yaml
git commit -m "test(app): Maestro e2e flow for the on-device self-test"
```

---

## Self-Review

**Spec coverage (this sub-project's goal — a VM-verified Android e2e):**
- On-device engine exercising real protocol codec + session router + roster → Task 1 (JVM-unit-verified). ✓
- Compose screen with Maestro-stable labels, launched on the emulator → Task 2 (screenshot-verified). ✓
- Maestro e2e flow run on `emulator-5554` asserting the result → Task 3 (controller-run, the payoff). ✓
- Deliberately out of scope (stated): `:core:transport` on Android (BouncyCastle-provider risk — separate follow-up), real pairing/permissions UI, and macOS (Maestro doesn't drive desktop).

**Placeholder scan:** No TBD/TODO; complete code for the engine, screen, test, and flow. Task 3's run step is inherently interactive (MCP + live device) and is marked controller-run with a concrete pass condition — not a placeholder.

**Type consistency:** `SelfTest.run(): SelfTestResult(passed, lines)` used identically in the unit test (Task 1) and the screen (Task 2); the exact strings `Compote Self-Test`, `Run self-test`, `SELF-TEST: PASS` are produced in Task 2 and asserted in Task 3. `:core:protocol` (`FrameCodec`, `Envelope.BodyCase.PING`) and `:core:session` (`PluginRegistry`/`PacketRouter`/`DeviceRoster`/`ConnectionState`) APIs match the merged modules.

**Environment note:** builds on branch `feat/android-app` (spike foundation, AGP 9.0.1); requires the booted `emulator-5554` (API 36) for Tasks 2–3; Task 1 is device-independent (JVM unit test).
