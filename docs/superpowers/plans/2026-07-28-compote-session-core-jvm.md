# Compote Session/Router Core (JVM) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the platform-independent (pure JVM) session/router layer that sits between transport and plugins — a plugin registry with capability aggregation, a packet router that demuxes inbound `Envelope`s to the owning plugin, a per-device connection state machine with defined legal transitions, and a thread-safe device roster.

**Architecture:** A new `:core:session` Gradle module depending on `:core:protocol` (for `Envelope`/`Identity`/`Envelope.BodyCase`). Everything is pure JVM logic — no Android, no network, no Apple frameworks — so it runs and is tested on the JVM. It closes the architecture review's §5.1 gap (nobody owned routing/capability-aggregation/device-state). Plugins depend on a narrow `PluginContext` seam (deviceId + a `send` back-channel) that the later transport-wiring integration implements, so this module never depends on `:core:transport`'s network code.

**Tech Stack:** Kotlin 2.3.20 (JVM, toolchain 25), Gradle 9.3.0 (existing wrapper), JUnit 5, `protobuf-javalite` (transitively, via `:core:protocol`). Pure JVM.

**This is sub-project 3a of M1.** It mirrors names/semantics a future Swift session layer (3b) will match. It does NOT build actual plugins (battery/ping), pairing UX, or the transport wiring (a later `Session` integration task ties this to `:core:transport`).

## Global Constraints

Verbatim from the spec and existing module conventions:
- **Own protocol, not KDE Connect.** No KDE Connect code/identifiers. Clean-room.
- **Forward compatibility:** a received `Envelope` whose `body` case is unknown or unregistered MUST be ignored (never error the connection) — matches `proto/PROTOCOL.md §2` and the spec's capability-negotiation degradation rule.
- **Capability model:** the advertised `Identity` capabilities are the union of enabled plugins' declared incoming/outgoing capability strings (spec §5.1). Negotiation itself lives in transport (`Handshake.negotiate`); this module produces the local union.
- **State machine (spec §5.5):** `DISCOVERED → PAIRING → PAIRED_OFFLINE → CONNECTING → CONNECTED → DEGRADED → OFFLINE`; `PAIRED_OFFLINE` is the common steady state (trusted device not present); `DEGRADED` = control channel up but payload failing. Only legal transitions allowed.
- **Thread-safety:** the roster is shared across connection threads; mutations must be safe under concurrent access (mirror the transport stores' `ConcurrentHashMap` + guarded read-modify-write intent).
- **No GPL/copyleft deps.** protobuf-javalite (BSD-3) only, transitively.
- **Module conventions:** match `:core:protocol`/`:core:transport` — Kotlin JVM `2.3.20`, `jvmToolchain(25)`, JUnit 5 (`junit-bom:5.11.3`), tests via `./gradlew` from `android/`.
- **Deferred-arch-note cleanup (do in Task 1):** change `:core:protocol`'s `protobuf-javalite` dependency from `implementation` to `api` scope, so `:core:session` (and future modules) get the protobuf runtime transitively instead of re-declaring it (recommended by the 2a review). Verify `:core:protocol`'s own tests still pass after the change.

---

## File Structure

```
android/settings.gradle.kts                          # add include(":core:session")
android/core/protocol/build.gradle.kts               # protobuf-javalite implementation -> api (deferred cleanup)
android/core/session/
  build.gradle.kts                                    # Kotlin JVM + :core:protocol + JUnit5
  src/main/kotlin/app/compote/session/
    Plugin.kt          # Plugin + PluginContext interfaces
    PluginRegistry.kt  # register, capability union, bodyCase -> plugin, conflict detection
    PacketRouter.kt    # route an Envelope to the owning plugin (ignore unknown)
    ConnectionState.kt # ConnectionState enum + ConnectionStateMachine (legal transitions)
    DeviceRoster.kt    # Device model + thread-safe roster with state-transition validation
  src/test/kotlin/app/compote/session/
    PluginRegistryTest.kt  PacketRouterTest.kt  ConnectionStateMachineTest.kt  DeviceRosterTest.kt
```

---

### Task 1: `:core:session` scaffold + `Plugin`/`PluginContext` + `PluginRegistry`

**Files:**
- Modify: `android/settings.gradle.kts` (add `include(":core:session")`)
- Modify: `android/core/protocol/build.gradle.kts` (protobuf-javalite `implementation` → `api`)
- Create: `android/core/session/build.gradle.kts`
- Create: `android/core/session/src/main/kotlin/app/compote/session/Plugin.kt`
- Create: `android/core/session/src/main/kotlin/app/compote/session/PluginRegistry.kt`
- Test: `android/core/session/src/test/kotlin/app/compote/session/PluginRegistryTest.kt`

**Interfaces:**
- Consumes: `app.compote.protocol.gen.{Envelope, Envelope.BodyCase}`.
- Produces: `interface PluginContext { val deviceId: String; fun send(envelope: Envelope) }`; `interface Plugin { val incomingCapabilities: Set<String>; val outgoingCapabilities: Set<String>; val handledBodyCases: Set<Envelope.BodyCase>; fun onEnvelope(envelope: Envelope, context: PluginContext) }`; `class PluginRegistry { fun register(plugin: Plugin); val incomingCapabilities: Set<String>; val outgoingCapabilities: Set<String>; fun pluginFor(bodyCase: Envelope.BodyCase): Plugin? }` — `register` throws `IllegalArgumentException` if a plugin claims a `BodyCase` already owned by another plugin.

- [ ] **Step 1: Add the module to settings and switch protobuf to api**

Edit `android/settings.gradle.kts` so the includes read:
```kotlin
rootProject.name = "compote"
include(":core:protocol")
include(":core:transport")
include(":core:session")
```
Edit `android/core/protocol/build.gradle.kts` — change the protobuf line from `implementation(...)` to `api(...)`:
```kotlin
    api("com.google.protobuf:protobuf-javalite:4.35.1")
```
(Leave everything else in that file unchanged.)

- [ ] **Step 2: Confirm the api-scope change didn't break `:core:protocol`**

Run: `cd android && ./gradlew :core:protocol:test; cd ..`
Expected: BUILD SUCCESSFUL (the api-vs-implementation change doesn't affect `:core:protocol`'s own compilation/tests; it only widens what downstream modules see).

- [ ] **Step 3: Create the module build file**

`android/core/session/build.gradle.kts`:
```kotlin
plugins {
    kotlin("jvm") version "2.3.20"
}
dependencies {
    implementation(project(":core:protocol"))
    testImplementation(platform("org.junit:junit-bom:5.11.3"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
tasks.test { useJUnitPlatform() }
kotlin { jvmToolchain(25) }
```

- [ ] **Step 4: Write the failing test**

`android/core/session/src/test/kotlin/app/compote/session/PluginRegistryTest.kt`:
```kotlin
package app.compote.session

import app.compote.protocol.gen.Envelope
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.assertThrows

private class FakePlugin(
    override val incomingCapabilities: Set<String>,
    override val outgoingCapabilities: Set<String>,
    override val handledBodyCases: Set<Envelope.BodyCase>,
) : Plugin {
    var received: Envelope? = null
    override fun onEnvelope(envelope: Envelope, context: PluginContext) { received = envelope }
}

class PluginRegistryTest {
    @Test
    fun aggregatesCapabilityUnionAcrossPlugins() {
        val reg = PluginRegistry()
        reg.register(FakePlugin(setOf("ping"), setOf("ping"), setOf(Envelope.BodyCase.PING)))
        reg.register(FakePlugin(setOf("battery"), setOf(), setOf(Envelope.BodyCase.BATTERY)))
        assertEquals(setOf("ping", "battery"), reg.incomingCapabilities)
        assertEquals(setOf("ping"), reg.outgoingCapabilities)
    }

    @Test
    fun mapsBodyCaseToOwningPlugin() {
        val reg = PluginRegistry()
        val ping = FakePlugin(setOf("ping"), setOf("ping"), setOf(Envelope.BodyCase.PING))
        reg.register(ping)
        assertSame(ping, reg.pluginFor(Envelope.BodyCase.PING))
        assertNull(reg.pluginFor(Envelope.BodyCase.BATTERY)) // unregistered
    }

    @Test
    fun rejectsTwoPluginsClaimingSameBodyCase() {
        val reg = PluginRegistry()
        reg.register(FakePlugin(setOf(), setOf(), setOf(Envelope.BodyCase.PING)))
        assertThrows<IllegalArgumentException> {
            reg.register(FakePlugin(setOf(), setOf(), setOf(Envelope.BodyCase.PING)))
        }
    }
}
```

- [ ] **Step 5: Run test to verify it fails**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.PluginRegistryTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: Plugin / PluginRegistry".

- [ ] **Step 6: Write the implementations**

`android/core/session/src/main/kotlin/app/compote/session/Plugin.kt`:
```kotlin
package app.compote.session

import app.compote.protocol.gen.Envelope

/** The narrow seam a plugin uses to identify the peer and send a reply. Implemented by the transport wiring. */
interface PluginContext {
    val deviceId: String
    fun send(envelope: Envelope)
}

/** A feature module (sms, notifications, battery, …). Declares its capabilities and the Envelope body cases it owns. */
interface Plugin {
    val incomingCapabilities: Set<String>
    val outgoingCapabilities: Set<String>
    val handledBodyCases: Set<Envelope.BodyCase>
    fun onEnvelope(envelope: Envelope, context: PluginContext)
}
```

`android/core/session/src/main/kotlin/app/compote/session/PluginRegistry.kt`:
```kotlin
package app.compote.session

import app.compote.protocol.gen.Envelope

/** Registers plugins, aggregates their capabilities, and maps an inbound Envelope body case to its owning plugin. */
class PluginRegistry {
    private val plugins = ArrayList<Plugin>()
    private val byBodyCase = HashMap<Envelope.BodyCase, Plugin>()

    fun register(plugin: Plugin) {
        for (case in plugin.handledBodyCases) {
            val existing = byBodyCase[case]
            require(existing == null) { "body case $case already handled by another plugin" }
        }
        plugins.add(plugin)
        for (case in plugin.handledBodyCases) byBodyCase[case] = plugin
    }

    val incomingCapabilities: Set<String>
        get() = plugins.flatMap { it.incomingCapabilities }.toSet()

    val outgoingCapabilities: Set<String>
        get() = plugins.flatMap { it.outgoingCapabilities }.toSet()

    fun pluginFor(bodyCase: Envelope.BodyCase): Plugin? = byBodyCase[bodyCase]
}
```

- [ ] **Step 7: Run test to verify it passes**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.PluginRegistryTest'; cd ..`
Expected: PASS (3 tests).

- [ ] **Step 8: Commit**

```bash
git add android/settings.gradle.kts android/core/protocol/build.gradle.kts \
        android/core/session/build.gradle.kts \
        android/core/session/src/main/kotlin/app/compote/session/Plugin.kt \
        android/core/session/src/main/kotlin/app/compote/session/PluginRegistry.kt \
        android/core/session/src/test/kotlin/app/compote/session/PluginRegistryTest.kt
git commit -m "feat(session): plugin registry with capability aggregation (JVM core); protocol protobuf api scope"
```

---

### Task 2: `PacketRouter`

**Files:**
- Create: `android/core/session/src/main/kotlin/app/compote/session/PacketRouter.kt`
- Test: `android/core/session/src/test/kotlin/app/compote/session/PacketRouterTest.kt`

**Interfaces:**
- Consumes: `PluginRegistry`/`Plugin`/`PluginContext` (Task 1); `Envelope`.
- Produces: `class PacketRouter(private val registry: PluginRegistry) { fun route(envelope: Envelope, context: PluginContext) }` — dispatches to `registry.pluginFor(envelope.bodyCase)?.onEnvelope(envelope, context)`; an unknown/unregistered/`BODY_NOT_SET` case is silently ignored (no throw, no-op).

- [ ] **Step 1: Write the failing test**

`android/core/session/src/test/kotlin/app/compote/session/PacketRouterTest.kt`:
```kotlin
package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.assertDoesNotThrow

private class RecordingPlugin(case: Envelope.BodyCase) : Plugin {
    override val incomingCapabilities = emptySet<String>()
    override val outgoingCapabilities = emptySet<String>()
    override val handledBodyCases = setOf(case)
    var received: Envelope? = null
    var ctxDeviceId: String? = null
    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        received = envelope; ctxDeviceId = context.deviceId
    }
}

private class FakeContext(override val deviceId: String) : PluginContext {
    override fun send(envelope: Envelope) {}
}

class PacketRouterTest {
    private fun pingEnv(msg: String) = Envelope.newBuilder()
        .setProtocolVersion(1).setPing(Ping.newBuilder().setMessage(msg).build()).build()

    @Test
    fun routesToOwningPlugin() {
        val reg = PluginRegistry()
        val ping = RecordingPlugin(Envelope.BodyCase.PING)
        reg.register(ping)
        PacketRouter(reg).route(pingEnv("hi"), FakeContext("dev-1"))
        assertEquals("hi", ping.received!!.ping.message)
        assertEquals("dev-1", ping.ctxDeviceId)
    }

    @Test
    fun ignoresUnregisteredBodyCaseWithoutThrowing() {
        val reg = PluginRegistry() // no plugins
        val ping = RecordingPlugin(Envelope.BodyCase.BATTERY)
        reg.register(ping)
        // route a PING envelope — no PING plugin registered
        assertDoesNotThrow { PacketRouter(reg).route(pingEnv("x"), FakeContext("d")) }
        assertNull(ping.received) // battery plugin not invoked for a ping
    }

    @Test
    fun ignoresEmptyBody() {
        val reg = PluginRegistry()
        val env = Envelope.newBuilder().setProtocolVersion(1).build() // BODY_NOT_SET
        assertDoesNotThrow { PacketRouter(reg).route(env, FakeContext("d")) }
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.PacketRouterTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: PacketRouter".

- [ ] **Step 3: Write the implementation**

`android/core/session/src/main/kotlin/app/compote/session/PacketRouter.kt`:
```kotlin
package app.compote.session

import app.compote.protocol.gen.Envelope

/** Demuxes an inbound Envelope to the plugin that owns its body case. Unknown/unowned cases are ignored (forward-compatible). */
class PacketRouter(private val registry: PluginRegistry) {
    fun route(envelope: Envelope, context: PluginContext) {
        val plugin = registry.pluginFor(envelope.bodyCase) ?: return
        plugin.onEnvelope(envelope, context)
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.PacketRouterTest'; cd ..`
Expected: PASS (3 tests).

- [ ] **Step 5: Commit**

```bash
git add android/core/session/src/main/kotlin/app/compote/session/PacketRouter.kt \
        android/core/session/src/test/kotlin/app/compote/session/PacketRouterTest.kt
git commit -m "feat(session): packet router with forward-compatible unknown-body handling"
```

---

### Task 3: `ConnectionState` + `ConnectionStateMachine`

**Files:**
- Create: `android/core/session/src/main/kotlin/app/compote/session/ConnectionState.kt`
- Test: `android/core/session/src/test/kotlin/app/compote/session/ConnectionStateMachineTest.kt`

**Interfaces:**
- Produces: `enum class ConnectionState { DISCOVERED, PAIRING, PAIRED_OFFLINE, CONNECTING, CONNECTED, DEGRADED, OFFLINE }`; `object ConnectionStateMachine { val allowed: Map<ConnectionState, Set<ConnectionState>>; fun canTransition(from: ConnectionState, to: ConnectionState): Boolean; fun transition(from: ConnectionState, to: ConnectionState): ConnectionState }` — `transition` returns `to` if legal, else throws `IllegalStateException`.

- [ ] **Step 1: Write the failing test**

`android/core/session/src/test/kotlin/app/compote/session/ConnectionStateMachineTest.kt`:
```kotlin
package app.compote.session

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.assertThrows
import app.compote.session.ConnectionState.*

class ConnectionStateMachineTest {
    @Test
    fun allowsTheHappyPathLifecycle() {
        assertTrue(ConnectionStateMachine.canTransition(DISCOVERED, PAIRING))
        assertTrue(ConnectionStateMachine.canTransition(PAIRING, CONNECTED))
        assertTrue(ConnectionStateMachine.canTransition(CONNECTED, DEGRADED))
        assertTrue(ConnectionStateMachine.canTransition(DEGRADED, CONNECTED))
        assertTrue(ConnectionStateMachine.canTransition(CONNECTED, PAIRED_OFFLINE))
        assertTrue(ConnectionStateMachine.canTransition(PAIRED_OFFLINE, CONNECTING))
        assertTrue(ConnectionStateMachine.canTransition(CONNECTING, CONNECTED))
    }

    @Test
    fun rejectsIllegalTransitions() {
        assertFalse(ConnectionStateMachine.canTransition(DISCOVERED, CONNECTED)) // must pair or connect first
        assertFalse(ConnectionStateMachine.canTransition(OFFLINE, DEGRADED))
        assertFalse(ConnectionStateMachine.canTransition(PAIRED_OFFLINE, CONNECTED)) // must go through CONNECTING
    }

    @Test
    fun transitionReturnsTargetOrThrows() {
        assertEquals(CONNECTED, ConnectionStateMachine.transition(CONNECTING, CONNECTED))
        assertThrows<IllegalStateException> { ConnectionStateMachine.transition(OFFLINE, DEGRADED) }
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.ConnectionStateMachineTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: ConnectionState / ConnectionStateMachine".

- [ ] **Step 3: Write the implementation**

`android/core/session/src/main/kotlin/app/compote/session/ConnectionState.kt`:
```kotlin
package app.compote.session

/** Per-device connection lifecycle (spec §5.5). PAIRED_OFFLINE is the common steady state; DEGRADED = control up, payload failing. */
enum class ConnectionState {
    DISCOVERED, PAIRING, PAIRED_OFFLINE, CONNECTING, CONNECTED, DEGRADED, OFFLINE
}

object ConnectionStateMachine {
    val allowed: Map<ConnectionState, Set<ConnectionState>> = mapOf(
        ConnectionState.DISCOVERED to setOf(ConnectionState.PAIRING, ConnectionState.CONNECTING, ConnectionState.OFFLINE),
        ConnectionState.PAIRING to setOf(ConnectionState.CONNECTED, ConnectionState.PAIRED_OFFLINE, ConnectionState.OFFLINE, ConnectionState.DISCOVERED),
        ConnectionState.PAIRED_OFFLINE to setOf(ConnectionState.CONNECTING, ConnectionState.OFFLINE),
        ConnectionState.CONNECTING to setOf(ConnectionState.CONNECTED, ConnectionState.PAIRED_OFFLINE, ConnectionState.OFFLINE),
        ConnectionState.CONNECTED to setOf(ConnectionState.DEGRADED, ConnectionState.PAIRED_OFFLINE, ConnectionState.OFFLINE),
        ConnectionState.DEGRADED to setOf(ConnectionState.CONNECTED, ConnectionState.PAIRED_OFFLINE, ConnectionState.OFFLINE),
        ConnectionState.OFFLINE to setOf(ConnectionState.CONNECTING, ConnectionState.DISCOVERED),
    )

    fun canTransition(from: ConnectionState, to: ConnectionState): Boolean =
        allowed[from]?.contains(to) ?: false

    fun transition(from: ConnectionState, to: ConnectionState): ConnectionState {
        check(canTransition(from, to)) { "illegal connection-state transition: $from -> $to" }
        return to
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.ConnectionStateMachineTest'; cd ..`
Expected: PASS (3 tests).

- [ ] **Step 5: Commit**

```bash
git add android/core/session/src/main/kotlin/app/compote/session/ConnectionState.kt \
        android/core/session/src/test/kotlin/app/compote/session/ConnectionStateMachineTest.kt
git commit -m "feat(session): connection state machine with defined legal transitions"
```

---

### Task 4: `DeviceRoster`

**Files:**
- Create: `android/core/session/src/main/kotlin/app/compote/session/DeviceRoster.kt`
- Test: `android/core/session/src/test/kotlin/app/compote/session/DeviceRosterTest.kt`

**Interfaces:**
- Consumes: `ConnectionState`/`ConnectionStateMachine` (Task 3); `app.compote.protocol.gen.Identity`.
- Produces: `data class Device(val deviceId: String, val displayName: String?, val state: ConnectionState, val identity: Identity?)`; `class DeviceRoster { fun upsert(deviceId: String, displayName: String? = null, identity: Identity? = null, initialState: ConnectionState = ConnectionState.DISCOVERED): Device; fun get(deviceId: String): Device?; fun all(): List<Device>; fun updateState(deviceId: String, to: ConnectionState): Device; fun remove(deviceId: String) }` — thread-safe; `updateState` validates via `ConnectionStateMachine` (throws `IllegalStateException` on an illegal transition) and throws `NoSuchElementException` for an unknown device; `upsert` on an existing device updates displayName/identity but preserves its current state.

- [ ] **Step 1: Write the failing test**

`android/core/session/src/test/kotlin/app/compote/session/DeviceRosterTest.kt`:
```kotlin
package app.compote.session

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.assertThrows
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class DeviceRosterTest {
    @Test
    fun upsertThenGet() {
        val roster = DeviceRoster()
        val d = roster.upsert("dev-1", displayName = "Rey's Pixel")
        assertEquals("dev-1", d.deviceId)
        assertEquals("Rey's Pixel", d.displayName)
        assertEquals(ConnectionState.DISCOVERED, d.state)
        assertEquals("Rey's Pixel", roster.get("dev-1")!!.displayName)
        assertNull(roster.get("nope"))
    }

    @Test
    fun updateStateAppliesTheStateMachine() {
        val roster = DeviceRoster()
        roster.upsert("d")
        roster.updateState("d", ConnectionState.PAIRING)
        val connected = roster.updateState("d", ConnectionState.CONNECTED)
        assertEquals(ConnectionState.CONNECTED, connected.state)
        // illegal jump is rejected
        assertThrows<IllegalStateException> { roster.updateState("d", ConnectionState.DISCOVERED) }
    }

    @Test
    fun updateStateOnUnknownDeviceThrows() {
        assertThrows<NoSuchElementException> { DeviceRoster().updateState("ghost", ConnectionState.OFFLINE) }
    }

    @Test
    fun upsertPreservesStateButUpdatesMetadata() {
        val roster = DeviceRoster()
        roster.upsert("d")
        roster.updateState("d", ConnectionState.PAIRING)
        val id = Identity.newBuilder().setDeviceId("d").setDeviceType(DeviceType.DEVICE_TYPE_PHONE).build()
        val updated = roster.upsert("d", displayName = "New Name", identity = id)
        assertEquals(ConnectionState.PAIRING, updated.state) // state preserved
        assertEquals("New Name", updated.displayName)
        assertEquals("d", updated.identity!!.deviceId)
    }

    @Test
    fun concurrentUpsertsAllLand() {
        val roster = DeviceRoster()
        val pool = Executors.newFixedThreadPool(8)
        val latch = CountDownLatch(200)
        repeat(200) { i ->
            pool.execute { roster.upsert("dev-$i"); latch.countDown() }
        }
        latch.await(5, TimeUnit.SECONDS)
        pool.shutdown()
        assertEquals(200, roster.all().size)
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.DeviceRosterTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: DeviceRoster / Device".

- [ ] **Step 3: Write the implementation**

`android/core/session/src/main/kotlin/app/compote/session/DeviceRoster.kt`:
```kotlin
package app.compote.session

import app.compote.protocol.gen.Identity
import java.util.concurrent.ConcurrentHashMap

data class Device(
    val deviceId: String,
    val displayName: String?,
    val state: ConnectionState,
    val identity: Identity?,
)

/** Thread-safe roster of known devices and their connection state. State changes are validated by ConnectionStateMachine. */
class DeviceRoster {
    private val devices = ConcurrentHashMap<String, Device>()

    fun upsert(
        deviceId: String,
        displayName: String? = null,
        identity: Identity? = null,
        initialState: ConnectionState = ConnectionState.DISCOVERED,
    ): Device = devices.compute(deviceId) { _, existing ->
        if (existing == null) {
            Device(deviceId, displayName, initialState, identity)
        } else {
            existing.copy(
                displayName = displayName ?: existing.displayName,
                identity = identity ?: existing.identity,
            )
        }
    }!!

    fun get(deviceId: String): Device? = devices[deviceId]

    fun all(): List<Device> = devices.values.toList()

    fun updateState(deviceId: String, to: ConnectionState): Device =
        devices.compute(deviceId) { _, existing ->
            existing ?: throw NoSuchElementException("unknown device: $deviceId")
            existing.copy(state = ConnectionStateMachine.transition(existing.state, to))
        }!!

    fun remove(deviceId: String) { devices.remove(deviceId) }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:session:test --tests 'app.compote.session.DeviceRosterTest'; cd ..`
Expected: PASS (5 tests).

- [ ] **Step 5: Run the whole module suite (exit criterion)**

Run: `cd android && ./gradlew :core:session:test; cd ..`
Expected: BUILD SUCCESSFUL — all tests across the 4 files pass. This is the sub-project's definition of done: a pure-JVM session/router core (plugin registry + capability union, packet router with forward-compatible unknown-body handling, connection state machine, thread-safe device roster).

- [ ] **Step 6: Commit**

```bash
git add android/core/session/src/main/kotlin/app/compote/session/DeviceRoster.kt \
        android/core/session/src/test/kotlin/app/compote/session/DeviceRosterTest.kt
git commit -m "feat(session): thread-safe device roster with state-transition validation"
```

---

## Self-Review

**Spec coverage (§5.1 module layout/session responsibilities, §5.5 state machine):**
- Plugin registry + capability aggregation (union for the Identity) → Task 1. ✓
- Packet router demuxing Envelope → owning plugin, unknown-body ignored (forward-compatible per PROTOCOL.md §2) → Task 2. ✓
- Per-device connection state machine with the spec §5.5 states + legal transitions → Task 3. ✓
- Thread-safe device roster (§5.1 "trusted-device roster") with state-transition validation → Task 4. ✓
- Deferred-arch cleanup: `:core:protocol` protobuf → `api` scope so future modules inherit it → Task 1. ✓
- Deliberately OUT of scope (stated): actual plugins (battery/ping), pairing UX, and the transport wiring (`PluginContext.send` + feeding decoded Envelopes into `PacketRouter` from a live `Connection`) — that is a later `Session` integration task that ties `:core:session` to `:core:transport`.

**Placeholder scan:** No TBD/TODO; every code and command step is complete.

**Type consistency:** `Plugin`/`PluginContext`/`PluginRegistry.{register,incomingCapabilities,outgoingCapabilities,pluginFor}`, `PacketRouter.route`, `ConnectionState` (7 states), `ConnectionStateMachine.{allowed,canTransition,transition}`, `Device(deviceId,displayName,state,identity)`, `DeviceRoster.{upsert,get,all,updateState,remove}` — names align across all tasks. `updateState` uses `ConnectionStateMachine.transition` (Task 3) exactly. `Envelope.BodyCase` (PING/BATTERY/IDENTITY/BODY_NOT_SET) is the javalite-generated enum from `:core:protocol`.

**Environment note:** pure JVM under the existing Temurin 25 / Gradle 9.3.0 toolchain; no Android SDK, network, or Apple frameworks needed.
