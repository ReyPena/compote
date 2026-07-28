# Compote Transport Core (JVM) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the platform-independent (pure JVM/Kotlin) transport core for Compote — self-signed per-device identity, TLS 1.3 mutual-auth over TCP with trust-on-first-use certificate pinning, a streaming frame reader/writer, the post-TLS identity/capability handshake, and a loopback UDP discovery beacon — all verified on localhost.

**Architecture:** A new `:core:transport` Gradle module depends on the existing `:core:protocol`. Everything here is pure JVM (no Android/`NsdManager`, no Apple frameworks) so it runs and is tested on the JVM. Certificates are generated with BouncyCastle; TLS uses `javax.net.ssl` with a custom pinning `TrustManager`. Discovery is defined behind a `Discovery` interface with a UDP-broadcast implementation that is testable on loopback; the mDNS/`NsdManager` and BLE/CDM bindings are explicitly OUT OF SCOPE here (they are Android/desktop platform adapters for a later sub-project).

**Tech Stack:** Kotlin 2.3.20 (JVM, toolchain 25), Gradle 9.3.0 (existing wrapper), JUnit 5, BouncyCastle (`bcprov-jdk18on`/`bcpkix-jdk18on`), `javax.net.ssl`, `java.net` sockets. Depends on `:core:protocol` (protobuf-javalite `Envelope`/`Identity`).

**This is sub-project 2a of M1**, building on the merged Protocol Foundation (`main`). Sub-project 2b (Swift transport + cross-language JVM↔Swift TLS interop) and the Android platform bindings (`NsdManager`, foreground service, BLE/CDM — which need the Android SDK + an emulator system image) follow in their own plans.

## Global Constraints

Verbatim from `docs/superpowers/specs/2026-07-22-android-mac-companion-design.md` and existing repo conventions:

- **Own protocol, not KDE Connect.** No KDE Connect code/identifiers/interop. Clean-room (implement from this plan + spec, not from reading KDE Connect source).
- **Transport:** TCP upgraded immediately to **TLS 1.3** with per-device **self-signed** certificates; **mutual** auth (both sides present a cert). Role convention: the dialer is the TLS client.
- **Trust:** **TOFU** certificate pinning keyed by a stable `device_id`; a **pinned-cert change is a hard fail** (evaluate → `CHANGED`), never a silent re-pin. Private keys/certs live in Keystore/Keychain in production; this JVM core uses in-memory + file-backed stores (platform secure-storage binding is a later adapter).
- **Framing:** length-prefixed (varint) protobuf `Envelope`; `MAX_FRAME_BYTES = 16 * 1024 * 1024`. (Reuses the wire format from `:core:protocol`; this module adds the *streaming* reader/writer.)
- **`device_id` is a stable per-install identifier independent of the cert** (so a reinstall producing a new cert under the same `device_id` is detectable as `CHANGED`). It is exchanged in the `Identity` message post-TLS.
- **Versioning/capabilities:** capability negotiation is by capability strings in `Identity`, never by protocol-version sniffing.
- **No GPL/copyleft deps.** BouncyCastle is under the permissive Bouncy Castle Licence (MIT-style) — allowed. Only permissive (MIT/BSD/Apache-2.0/BC) runtime deps.
- **Module conventions:** match `:core:protocol` — Kotlin JVM plugin `2.3.20`, `jvmToolchain(25)`, JUnit 5 (`junit-bom:5.11.3`), tests via `./gradlew` from `android/`.

---

## File Structure

```
android/settings.gradle.kts                         # add include(":core:transport")
android/core/transport/
  build.gradle.kts                                   # Kotlin JVM + :core:protocol + BouncyCastle + JUnit5
  src/main/kotlin/app/compote/transport/
    DeviceIdentity.kt      # keypair + self-signed cert + stable device_id
    FrameStream.kt         # streaming varint-framed Envelope read/write over streams
    TrustStore.kt          # Trust enum + TrustStore interface + InMemoryTrustStore
    Tls.kt                 # SSLContext factory + PinningTrustManager
    Handshake.kt           # post-TLS Identity exchange + capability negotiation
    Connection.kt          # ties TLS session + handshake + trust decision -> Session
    Discovery.kt           # Discovery interface + DiscoveredPeer
    UdpBeacon.kt           # UDP-broadcast Discovery implementation (loopback-testable)
    FileTrustStore.kt      # file-backed persistent TrustStore
  src/test/kotlin/app/compote/transport/
    DeviceIdentityTest.kt  FrameStreamTest.kt  TrustStoreTest.kt
    TlsLoopbackTest.kt  HandshakeTest.kt  ConnectionTest.kt
    UdpBeaconTest.kt  FileTrustStoreTest.kt
```

Each file has one responsibility; each depends only on `:core:protocol` types and earlier files in this module.

---

### Task 1: `:core:transport` module scaffold + `DeviceIdentity`

**Files:**
- Modify: `android/settings.gradle.kts` (add `include(":core:transport")`)
- Create: `android/core/transport/build.gradle.kts`
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/DeviceIdentity.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/DeviceIdentityTest.kt`

**Interfaces:**
- Produces: `class DeviceIdentity(val deviceId: String, val keyPair: java.security.KeyPair, val certificate: java.security.cert.X509Certificate)` with `companion object { fun generate(deviceId: String = UUID.randomUUID().toString(), notBefore: Instant = Instant.now(), lifetime: Duration = Duration.ofDays(3650), serial: BigInteger = BigInteger.valueOf(System.currentTimeMillis())): DeviceIdentity }`.

- [ ] **Step 1: Add the module to settings**

Edit `android/settings.gradle.kts` — change the include line to:
```kotlin
rootProject.name = "compote"
include(":core:protocol")
include(":core:transport")
```

- [ ] **Step 2: Create the module build file**

`android/core/transport/build.gradle.kts`:
```kotlin
plugins {
    kotlin("jvm") version "2.3.20"
}
dependencies {
    implementation(project(":core:protocol"))
    implementation("org.bouncycastle:bcprov-jdk18on:1.78.1")
    implementation("org.bouncycastle:bcpkix-jdk18on:1.78.1")
    testImplementation(platform("org.junit:junit-bom:5.11.3"))
    testImplementation("org.junit.jupiter:junit-jupiter")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}
tasks.test { useJUnitPlatform() }
kotlin { jvmToolchain(25) }
```
Note: if BouncyCastle `1.78.1` fails to resolve, bump to the latest `1.x` (still the permissive Bouncy Castle Licence) and note it in the report — do not switch libraries.

- [ ] **Step 3: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/DeviceIdentityTest.kt`:
```kotlin
package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import java.time.Instant

class DeviceIdentityTest {
    @Test
    fun generatesSelfSignedCertBoundToDeviceId() {
        val id = DeviceIdentity.generate(deviceId = "dev-123")
        // deviceId is carried and stable
        assertEquals("dev-123", id.deviceId)
        // subject CN contains the deviceId
        assertTrue(id.certificate.subjectX500Principal.name.contains("dev-123"))
        // self-signed: verifies under its own public key, and issuer == subject
        id.certificate.verify(id.keyPair.public)
        assertEquals(id.certificate.subjectX500Principal, id.certificate.issuerX500Principal)
        // currently valid
        id.certificate.checkValidity()
    }

    @Test
    fun distinctGenerationsHaveDistinctDeviceIds() {
        val a = DeviceIdentity.generate()
        val b = DeviceIdentity.generate()
        assertTrue(a.deviceId != b.deviceId)
    }
}
```

- [ ] **Step 4: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.DeviceIdentityTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: DeviceIdentity".

- [ ] **Step 5: Write the implementation**

`android/core/transport/src/main/kotlin/app/compote/transport/DeviceIdentity.kt`:
```kotlin
package app.compote.transport

import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.bouncycastle.asn1.x500.X500Name
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.cert.X509Certificate
import java.time.Duration
import java.time.Instant
import java.util.Date
import java.util.UUID

/** A device's stable identity: a per-install id plus an EC keypair and a self-signed X.509 cert. */
class DeviceIdentity(
    val deviceId: String,
    val keyPair: KeyPair,
    val certificate: X509Certificate,
) {
    companion object {
        fun generate(
            deviceId: String = UUID.randomUUID().toString(),
            notBefore: Instant = Instant.now(),
            lifetime: Duration = Duration.ofDays(3650),
            serial: BigInteger = BigInteger.valueOf(System.currentTimeMillis()),
        ): DeviceIdentity {
            val kpg = KeyPairGenerator.getInstance("EC")
            kpg.initialize(256) // secp256r1 / P-256
            val kp = kpg.generateKeyPair()
            val name = X500Name("CN=$deviceId")
            val builder = JcaX509v3CertificateBuilder(
                name, serial, Date.from(notBefore), Date.from(notBefore.plus(lifetime)), name, kp.public,
            )
            val signer = JcaContentSignerBuilder("SHA256withECDSA").build(kp.private)
            val cert = JcaX509CertificateConverter().getCertificate(builder.build(signer))
            return DeviceIdentity(deviceId, kp, cert)
        }
    }
}
```

- [ ] **Step 6: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.DeviceIdentityTest'; cd ..`
Expected: PASS (2 tests).

- [ ] **Step 7: Commit**

```bash
git add android/settings.gradle.kts android/core/transport/build.gradle.kts \
        android/core/transport/src/main/kotlin/app/compote/transport/DeviceIdentity.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/DeviceIdentityTest.kt
git commit -m "feat(transport): device identity with self-signed cert (JVM core)"
```

---

### Task 2: `FrameStream` — streaming framed Envelope read/write

**Files:**
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/FrameStream.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/FrameStreamTest.kt`

**Interfaces:**
- Consumes: `app.compote.protocol.gen.Envelope`, `Ping` (`:core:protocol`).
- Produces: `object FrameStream { const val MAX_FRAME_BYTES: Int = 16777216; fun write(out: java.io.OutputStream, env: Envelope); fun read(input: java.io.InputStream): Envelope? }`. `read` returns the next frame, or `null` on a clean EOF at a frame boundary; throws `IllegalArgumentException`/`EOFException` on a malformed or truncated frame. This is the streaming counterpart to `:core:protocol`'s single-buffer `FrameCodec` (closes the "JVM decode is single-frame" review finding).

- [ ] **Step 1: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/FrameStreamTest.kt`:
```kotlin
package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.assertThrows
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream

class FrameStreamTest {
    private fun ping(msg: String) = Envelope.newBuilder()
        .setProtocolVersion(1).setPing(Ping.newBuilder().setMessage(msg).build()).build()

    @Test
    fun readsBackMultipleFramesThenNullAtEof() {
        val buf = ByteArrayOutputStream()
        FrameStream.write(buf, ping("a"))
        FrameStream.write(buf, ping("bb"))
        val input = ByteArrayInputStream(buf.toByteArray())
        assertEquals("a", FrameStream.read(input)!!.ping.message)
        assertEquals("bb", FrameStream.read(input)!!.ping.message)
        assertNull(FrameStream.read(input)) // clean EOF at boundary
    }

    @Test
    fun handlesPartialReads() {
        val buf = ByteArrayOutputStream()
        FrameStream.write(buf, ping("chunked"))
        // an InputStream that returns one byte at a time
        val slow = object : InputStream() {
            val data = buf.toByteArray(); var i = 0
            override fun read(): Int = if (i < data.size) data[i++].toInt() and 0xFF else -1
        }
        assertEquals("chunked", FrameStream.read(slow)!!.ping.message)
    }

    @Test
    fun rejectsTruncatedBody() {
        // length says 5 but only 2 bytes follow
        val input = ByteArrayInputStream(byteArrayOf(0x05, 0x00, 0x00))
        assertThrows<Exception> { FrameStream.read(input) }
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.FrameStreamTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: FrameStream".

- [ ] **Step 3: Write the implementation**

`android/core/transport/src/main/kotlin/app/compote/transport/FrameStream.kt`:
```kotlin
package app.compote.transport

import app.compote.protocol.gen.Envelope
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream

/** Reads/writes a stream of length-prefixed (varint) Envelope frames. */
object FrameStream {
    const val MAX_FRAME_BYTES: Int = 16 * 1024 * 1024

    fun write(out: OutputStream, env: Envelope) {
        val body = env.toByteArray()
        var v = body.size.toLong()
        while (true) {
            val b = (v and 0x7F).toInt()
            v = v ushr 7
            if (v == 0L) { out.write(b); break }
            out.write(b or 0x80)
        }
        out.write(body)
        out.flush()
    }

    /** Next frame, or null on a clean EOF at a frame boundary. */
    fun read(input: InputStream): Envelope? {
        var shift = 0
        var len = 0L
        var started = false
        while (true) {
            val b = input.read()
            if (b < 0) {
                if (!started) return null
                throw EOFException("EOF mid length varint")
            }
            started = true
            len = len or ((b.toLong() and 0x7F) shl shift)
            if (b and 0x80 == 0) break
            shift += 7
            if (shift >= 64) throw IllegalArgumentException("length varint too long")
        }
        if (len < 0 || len > MAX_FRAME_BYTES) throw IllegalArgumentException("frame length out of bounds: $len")
        val body = ByteArray(len.toInt())
        var off = 0
        while (off < body.size) {
            val n = input.read(body, off, body.size - off)
            if (n < 0) throw EOFException("EOF mid frame body")
            off += n
        }
        return Envelope.parseFrom(body)
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.FrameStreamTest'; cd ..`
Expected: PASS (3 tests).

- [ ] **Step 5: Commit**

```bash
git add android/core/transport/src/main/kotlin/app/compote/transport/FrameStream.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/FrameStreamTest.kt
git commit -m "feat(transport): streaming framed Envelope reader/writer"
```

---

### Task 3: `TrustStore` — TOFU trust model

**Files:**
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/TrustStore.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/TrustStoreTest.kt`

**Interfaces:**
- Produces: `enum class Trust { TRUSTED, UNKNOWN, CHANGED }`; `interface TrustStore { fun pin(deviceId: String, cert: X509Certificate); fun pinned(deviceId: String): X509Certificate?; fun evaluate(deviceId: String, presented: X509Certificate): Trust; fun unpin(deviceId: String) }`; `class InMemoryTrustStore : TrustStore`.

- [ ] **Step 1: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/TrustStoreTest.kt`:
```kotlin
package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull

class TrustStoreTest {
    private val a = DeviceIdentity.generate(deviceId = "peer-A")
    private val aAgain = DeviceIdentity.generate(deviceId = "peer-A") // same id, different cert

    @Test
    fun unknownUntilPinned() {
        val store = InMemoryTrustStore()
        assertEquals(Trust.UNKNOWN, store.evaluate("peer-A", a.certificate))
        assertNull(store.pinned("peer-A"))
    }

    @Test
    fun trustedWhenSameCert() {
        val store = InMemoryTrustStore()
        store.pin("peer-A", a.certificate)
        assertEquals(Trust.TRUSTED, store.evaluate("peer-A", a.certificate))
    }

    @Test
    fun changedWhenDifferentCertForSameId() {
        val store = InMemoryTrustStore()
        store.pin("peer-A", a.certificate)
        assertEquals(Trust.CHANGED, store.evaluate("peer-A", aAgain.certificate))
    }

    @Test
    fun unpinResetsToUnknown() {
        val store = InMemoryTrustStore()
        store.pin("peer-A", a.certificate)
        store.unpin("peer-A")
        assertEquals(Trust.UNKNOWN, store.evaluate("peer-A", a.certificate))
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.TrustStoreTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: TrustStore" / "Trust".

- [ ] **Step 3: Write the implementation**

`android/core/transport/src/main/kotlin/app/compote/transport/TrustStore.kt`:
```kotlin
package app.compote.transport

import java.security.cert.X509Certificate

enum class Trust { TRUSTED, UNKNOWN, CHANGED }

/** Trust-on-first-use pinning: device_id -> the cert pinned at pair time. */
interface TrustStore {
    fun pin(deviceId: String, cert: X509Certificate)
    fun pinned(deviceId: String): X509Certificate?
    fun evaluate(deviceId: String, presented: X509Certificate): Trust
    fun unpin(deviceId: String)
}

class InMemoryTrustStore : TrustStore {
    private val pins = HashMap<String, X509Certificate>()
    override fun pin(deviceId: String, cert: X509Certificate) { pins[deviceId] = cert }
    override fun pinned(deviceId: String): X509Certificate? = pins[deviceId]
    override fun evaluate(deviceId: String, presented: X509Certificate): Trust {
        val known = pins[deviceId] ?: return Trust.UNKNOWN
        return if (known.encoded.contentEquals(presented.encoded)) Trust.TRUSTED else Trust.CHANGED
    }
    override fun unpin(deviceId: String) { pins.remove(deviceId) }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.TrustStoreTest'; cd ..`
Expected: PASS (4 tests).

- [ ] **Step 5: Commit**

```bash
git add android/core/transport/src/main/kotlin/app/compote/transport/TrustStore.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/TrustStoreTest.kt
git commit -m "feat(transport): TOFU trust store (in-memory)"
```

---

### Task 4: `Tls` — TLS 1.3 mutual auth with pinning trust manager

**Files:**
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/Tls.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/TlsLoopbackTest.kt`

**Interfaces:**
- Consumes: `DeviceIdentity` (Task 1), `TrustStore`/`Trust` (Task 3).
- Produces: `object Tls { fun sslContext(identity: DeviceIdentity, trustManager: javax.net.ssl.X509TrustManager): javax.net.ssl.SSLContext }`; `class PinningTrustManager(trustStore: TrustStore, expectedDeviceId: String?) : javax.net.ssl.X509ExtendedTrustManager` where a non-null `expectedDeviceId` (outgoing connections, target known from discovery) rejects a `CHANGED` cert during the handshake, while a null `expectedDeviceId` (incoming connections) accepts the TLS handshake for later app-layer trust evaluation.

- [ ] **Step 1: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/TlsLoopbackTest.kt`:
```kotlin
package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.assertThrows
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

class TlsLoopbackTest {
    private fun serverSocket(identity: DeviceIdentity, tm: PinningTrustManager): SSLServerSocket {
        val ss = Tls.sslContext(identity, tm).serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true
        ss.enabledProtocols = arrayOf("TLSv1.3")
        return ss
    }

    @Test
    fun mutualTlsWithMatchingPinsExchangesData() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        val serverStore = InMemoryTrustStore().apply { pin("cli", client.certificate) }
        val clientStore = InMemoryTrustStore().apply { pin("srv", server.certificate) }

        val ss = serverSocket(server, PinningTrustManager(serverStore, expectedDeviceId = "cli"))
        val port = ss.localPort
        val got = CompletableFuture<String>()
        thread {
            val s = ss.accept() as SSLSocket
            s.startHandshake()
            got.complete(s.inputStream.bufferedReader().readLine())
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, expectedDeviceId = "srv"))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        cs.startHandshake()
        cs.outputStream.write("hello\n".toByteArray()); cs.outputStream.flush()
        assertEquals("hello", got.get(5, TimeUnit.SECONDS))
        assertEquals("TLSv1.3", cs.session.protocol)
        cs.close()
    }

    @Test
    fun clientRejectsServerWhosePinChanged() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val impostor = DeviceIdentity.generate(deviceId = "srv") // same id, different cert
        val client = DeviceIdentity.generate(deviceId = "cli")
        // client pinned the impostor's cert for "srv", but the real server presents a different one
        val clientStore = InMemoryTrustStore().apply { pin("srv", impostor.certificate) }
        val serverStore = InMemoryTrustStore() // accepts unknown client (expectedDeviceId null on server side here)

        val ss = serverSocket(server, PinningTrustManager(serverStore, expectedDeviceId = null))
        val port = ss.localPort
        thread { try { (ss.accept() as SSLSocket).startHandshake() } catch (_: Exception) {} finally { ss.close() } }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, expectedDeviceId = "srv"))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        assertThrows<SSLHandshakeException> { cs.startHandshake() }
        cs.close()
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.TlsLoopbackTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: Tls" / "PinningTrustManager".

- [ ] **Step 3: Write the implementation**

`android/core/transport/src/main/kotlin/app/compote/transport/Tls.kt`:
```kotlin
package app.compote.transport

import java.net.Socket
import java.security.KeyStore
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedTrustManager
import javax.net.ssl.X509TrustManager

object Tls {
    private val EMPTY = CharArray(0)

    fun sslContext(identity: DeviceIdentity, trustManager: X509TrustManager): SSLContext {
        val ks = KeyStore.getInstance("PKCS12")
        ks.load(null, null)
        ks.setKeyEntry("self", identity.keyPair.private, EMPTY, arrayOf(identity.certificate))
        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
        kmf.init(ks, EMPTY)
        return SSLContext.getInstance("TLSv1.3").apply {
            init(kmf.keyManagers, arrayOf(trustManager), null)
        }
    }
}

/**
 * TOFU pinning trust manager.
 * - expectedDeviceId != null (outgoing, target known): reject a CHANGED cert during the handshake;
 *   TRUSTED and UNKNOWN both proceed (UNKNOWN means unpaired — pairing pins later).
 * - expectedDeviceId == null (incoming): accept any well-formed peer cert; the app layer evaluates
 *   trust after the Identity exchange (see Connection).
 */
class PinningTrustManager(
    private val trustStore: TrustStore,
    private val expectedDeviceId: String?,
) : X509ExtendedTrustManager() {

    private fun check(chain: Array<out X509Certificate>) {
        if (chain.isEmpty()) throw CertificateException("empty cert chain")
        val leaf = chain[0]
        val id = expectedDeviceId ?: return
        if (trustStore.evaluate(id, leaf) == Trust.CHANGED) {
            throw CertificateException("pinned certificate changed for device $id")
        }
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String) = check(chain)
    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String, socket: Socket?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String, socket: Socket?) = check(chain)
    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String, engine: SSLEngine?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String, engine: SSLEngine?) = check(chain)
    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.TlsLoopbackTest'; cd ..`
Expected: PASS (2 tests). If the handshake hangs, confirm both sides set `enabledProtocols = ["TLSv1.3"]` and the server sets `needClientAuth = true`.

- [ ] **Step 5: Commit**

```bash
git add android/core/transport/src/main/kotlin/app/compote/transport/Tls.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/TlsLoopbackTest.kt
git commit -m "feat(transport): TLS 1.3 mutual auth with TOFU pinning trust manager"
```

---

### Task 5: `Handshake` — identity exchange + capability negotiation

**Files:**
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/Handshake.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/HandshakeTest.kt`

**Interfaces:**
- Consumes: `FrameStream` (Task 2); `app.compote.protocol.gen.{Envelope, Identity}`.
- Produces: `object Handshake { fun exchange(input: java.io.InputStream, output: java.io.OutputStream, local: Identity): Identity; fun negotiate(local: Identity, peer: Identity): Set<String> }`. `exchange` writes the local `Identity` (wrapped in an `Envelope`) then reads the peer's; `negotiate` returns the capabilities usable in at least one direction: `(local.outgoing ∩ peer.incoming) ∪ (local.incoming ∩ peer.outgoing)`.

- [ ] **Step 1: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/HandshakeTest.kt`:
```kotlin
package app.compote.transport

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class HandshakeTest {
    private fun identity(id: String, incoming: List<String>, outgoing: List<String>) =
        Identity.newBuilder().setDeviceId(id).setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1).addAllIncomingCapabilities(incoming)
            .addAllOutgoingCapabilities(outgoing).build()

    @Test
    fun exchangesIdentitiesOverPipes() {
        // two connected pipe pairs simulate a duplex socket
        val aToB = PipedOutputStream(); val bReadsA = PipedInputStream(aToB)
        val bToA = PipedOutputStream(); val aReadsB = PipedInputStream(bToA)
        val alice = identity("alice", listOf("compote.ping"), listOf("compote.ping"))
        val bob = identity("bob", listOf("compote.ping"), listOf("compote.ping"))

        val bPeer = CompletableFuture<Identity>()
        thread { bPeer.complete(Handshake.exchange(bReadsA, bToA, bob)) }
        val aPeer = Handshake.exchange(aReadsB, aToB, alice)

        assertEquals("bob", aPeer.deviceId)
        assertEquals("alice", bPeer.get(5, TimeUnit.SECONDS).deviceId)
    }

    @Test
    fun negotiatesBidirectionalCapabilities() {
        val local = identity("l", incoming = listOf("sms", "clipboard"), outgoing = listOf("battery"))
        val peer = identity("p", incoming = listOf("battery"), outgoing = listOf("sms"))
        // local can send battery (peer receives it); local can receive sms (peer sends it)
        assertEquals(setOf("battery", "sms"), Handshake.negotiate(local, peer))
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.HandshakeTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: Handshake".

- [ ] **Step 3: Write the implementation**

`android/core/transport/src/main/kotlin/app/compote/transport/Handshake.kt`:
```kotlin
package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Identity
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream

object Handshake {
    /** Sends the local Identity and reads the peer's. */
    fun exchange(input: InputStream, output: OutputStream, local: Identity): Identity {
        FrameStream.write(output, Envelope.newBuilder().setProtocolVersion(1).setIdentity(local).build())
        val env = FrameStream.read(input) ?: throw EOFException("peer closed before sending identity")
        require(env.hasIdentity()) { "expected identity, got ${env.bodyCase}" }
        return env.identity
    }

    /** Capabilities usable in at least one direction. */
    fun negotiate(local: Identity, peer: Identity): Set<String> {
        val canSend = local.outgoingCapabilitiesList.toSet() intersect peer.incomingCapabilitiesList.toSet()
        val canReceive = local.incomingCapabilitiesList.toSet() intersect peer.outgoingCapabilitiesList.toSet()
        return canSend union canReceive
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.HandshakeTest'; cd ..`
Expected: PASS (2 tests).

- [ ] **Step 5: Commit**

```bash
git add android/core/transport/src/main/kotlin/app/compote/transport/Handshake.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/HandshakeTest.kt
git commit -m "feat(transport): identity exchange and capability negotiation"
```

---

### Task 6: `Connection` — TLS + handshake + trust decision → `Session`

**Files:**
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/Connection.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/ConnectionTest.kt`

**Interfaces:**
- Consumes: `Tls`/`PinningTrustManager` (Task 4), `Handshake` (Task 5), `TrustStore`/`Trust` (Task 3), `DeviceIdentity` (Task 1), `app.compote.protocol.gen.Identity`.
- Produces: `data class Session(val peer: Identity, val negotiated: Set<String>, val trust: Trust)`; `object Connection { fun establish(socket: javax.net.ssl.SSLSocket, localIdentity: Identity, trustStore: TrustStore): Session }`. After the TLS handshake, `establish` exchanges identities, reads the peer's leaf cert from the TLS session, and computes `trust = trustStore.evaluate(peer.deviceId, presentedLeafCert)`. It does NOT itself reject `CHANGED` on incoming links — the caller inspects `session.trust` and drops `CHANGED`.

- [ ] **Step 1: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/ConnectionTest.kt`:
```kotlin
package app.compote.transport

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

class ConnectionTest {
    private fun idProto(d: DeviceIdentity, caps: List<String>) =
        Identity.newBuilder().setDeviceId(d.deviceId).setDeviceType(DeviceType.DEVICE_TYPE_DESKTOP)
            .setProtocolVersion(1).addAllIncomingCapabilities(caps).addAllOutgoingCapabilities(caps).build()

    @Test
    fun establishesSessionWithTrustAndCapabilities() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        val serverStore = InMemoryTrustStore().apply { pin("cli", client.certificate) }
        val clientStore = InMemoryTrustStore().apply { pin("srv", server.certificate) }

        val ss = Tls.sslContext(server, PinningTrustManager(serverStore, "cli"))
            .serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true; ss.enabledProtocols = arrayOf("TLSv1.3")
        val port = ss.localPort
        val serverSession = CompletableFuture<Session>()
        thread {
            val s = ss.accept() as SSLSocket
            serverSession.complete(Connection.establish(s, idProto(server, listOf("compote.ping")), serverStore))
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, "srv"))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        val clientSession = Connection.establish(cs, idProto(client, listOf("compote.ping")), clientStore)

        assertEquals("srv", clientSession.peer.deviceId)
        assertEquals(Trust.TRUSTED, clientSession.trust)
        assertEquals(setOf("compote.ping"), clientSession.negotiated)
        val srv = serverSession.get(5, TimeUnit.SECONDS)
        assertEquals("cli", srv.peer.deviceId)
        assertEquals(Trust.TRUSTED, srv.trust)
        cs.close()
    }

    @Test
    fun reportsChangedTrustToCaller() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val impostor = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        // client accepts the handshake (expectedDeviceId null) but has a DIFFERENT cert pinned for "srv"
        val clientStore = InMemoryTrustStore().apply { pin("srv", impostor.certificate) }

        val ss = Tls.sslContext(server, PinningTrustManager(InMemoryTrustStore(), null))
            .serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true; ss.enabledProtocols = arrayOf("TLSv1.3")
        val port = ss.localPort
        thread {
            val s = ss.accept() as SSLSocket
            try { Connection.establish(s, idProto(server, listOf()), InMemoryTrustStore()) } catch (_: Exception) {}
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, expectedDeviceId = null))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        val session = Connection.establish(cs, idProto(client, listOf()), clientStore)
        assertEquals(Trust.CHANGED, session.trust)
        cs.close()
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.ConnectionTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: Connection" / "Session".

- [ ] **Step 3: Write the implementation**

`android/core/transport/src/main/kotlin/app/compote/transport/Connection.kt`:
```kotlin
package app.compote.transport

import app.compote.protocol.gen.Identity
import java.security.cert.X509Certificate
import javax.net.ssl.SSLSocket

data class Session(
    val peer: Identity,
    val negotiated: Set<String>,
    val trust: Trust,
)

object Connection {
    /**
     * Runs the post-TLS handshake over an established mutual-TLS socket and evaluates trust.
     * Ensures the TLS handshake has completed (so the peer cert is available), exchanges Identity,
     * then evaluates the presented leaf cert against the trust store under the peer's device_id.
     */
    fun establish(socket: SSLSocket, localIdentity: Identity, trustStore: TrustStore): Session {
        socket.startHandshake()
        val peer = Handshake.exchange(socket.inputStream, socket.outputStream, localIdentity)
        val presented = socket.session.peerCertificates.first() as X509Certificate
        val trust = trustStore.evaluate(peer.deviceId, presented)
        val negotiated = Handshake.negotiate(localIdentity, peer)
        return Session(peer, negotiated, trust)
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.ConnectionTest'; cd ..`
Expected: PASS (2 tests).

- [ ] **Step 5: Commit**

```bash
git add android/core/transport/src/main/kotlin/app/compote/transport/Connection.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/ConnectionTest.kt
git commit -m "feat(transport): connection establishment with session + trust decision"
```

---

### Task 7: `Discovery` + `UdpBeacon` — loopback-testable discovery

**Files:**
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/Discovery.kt`
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/UdpBeacon.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/UdpBeaconTest.kt`

**Interfaces:**
- Produces: `data class DiscoveredPeer(val deviceId: String, val host: String, val port: Int)`; `interface Discovery { fun browse(onPeer: (DiscoveredPeer) -> Unit): AutoCloseable }`; `class UdpBeacon(private val udpPort: Int)` with `fun advertise(deviceId: String, tcpPort: Int): AutoCloseable` (periodically broadcasts an identity beacon datagram) and `fun browse(onPeer: (DiscoveredPeer) -> Unit): AutoCloseable` (listens for beacons). Beacon datagram wire form: ASCII `"compote:v1:" + deviceId + ":" + tcpPort`. NOTE: this is the transport-agnostic discovery contract; the production Android `NsdManager`/mDNS and macOS Bonjour implementations are separate adapters (out of scope here) that satisfy the same `Discovery` interface.

- [ ] **Step 1: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/UdpBeaconTest.kt`:
```kotlin
package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

class UdpBeaconTest {
    @Test
    fun advertisedBeaconIsDiscovered() {
        val udpPort = 45999
        val beacon = UdpBeacon(udpPort)
        val found = CompletableFuture<DiscoveredPeer>()
        val browser = beacon.browse { peer -> if (!found.isDone) found.complete(peer) }
        val advert = beacon.advertise(deviceId = "dev-xyz", tcpPort = 51820)
        try {
            val peer = found.get(5, TimeUnit.SECONDS)
            assertEquals("dev-xyz", peer.deviceId)
            assertEquals(51820, peer.port)
        } finally {
            advert.close(); browser.close()
        }
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.UdpBeaconTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: UdpBeacon".

- [ ] **Step 3: Write the implementations**

`android/core/transport/src/main/kotlin/app/compote/transport/Discovery.kt`:
```kotlin
package app.compote.transport

data class DiscoveredPeer(val deviceId: String, val host: String, val port: Int)

/** Transport-agnostic discovery. Production impls: mDNS/NsdManager (Android), Bonjour (macOS). */
interface Discovery {
    fun browse(onPeer: (DiscoveredPeer) -> Unit): AutoCloseable
}
```

`android/core/transport/src/main/kotlin/app/compote/transport/UdpBeacon.kt`:
```kotlin
package app.compote.transport

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import kotlin.concurrent.thread

/** UDP-broadcast discovery beacon. Loopback-testable; a fallback to mDNS in production. */
class UdpBeacon(private val udpPort: Int) : Discovery {
    private companion object { const val PREFIX = "compote:v1:" }

    fun advertise(deviceId: String, tcpPort: Int): AutoCloseable {
        val socket = DatagramSocket().apply { broadcast = true }
        val payload = "$PREFIX$deviceId:$tcpPort".toByteArray()
        @Volatile var running = true
        val t = thread(isDaemon = true) {
            val addr = InetAddress.getByName("255.255.255.255")
            val loop = InetAddress.getByName("127.0.0.1")
            while (running) {
                runCatching { socket.send(DatagramPacket(payload, payload.size, addr, udpPort)) }
                // loopback copy so tests (and same-host peers) see it without a broadcast-capable NIC
                runCatching { socket.send(DatagramPacket(payload, payload.size, loop, udpPort)) }
                Thread.sleep(500)
            }
        }
        return AutoCloseable { running = false; t.interrupt(); socket.close() }
    }

    override fun browse(onPeer: (DiscoveredPeer) -> Unit): AutoCloseable {
        val socket = DatagramSocket(null).apply {
            reuseAddress = true
            bind(java.net.InetSocketAddress(udpPort))
        }
        @Volatile var running = true
        val t = thread(isDaemon = true) {
            val buf = ByteArray(256)
            while (running) {
                val pkt = DatagramPacket(buf, buf.size)
                val ok = runCatching { socket.receive(pkt) }.isSuccess
                if (!ok) continue
                val text = String(pkt.data, 0, pkt.length)
                if (!text.startsWith(PREFIX)) continue
                val rest = text.removePrefix(PREFIX)
                val idx = rest.lastIndexOf(':')
                if (idx <= 0) continue
                val deviceId = rest.substring(0, idx)
                val port = rest.substring(idx + 1).toIntOrNull() ?: continue
                onPeer(DiscoveredPeer(deviceId, pkt.address.hostAddress, port))
            }
        }
        return AutoCloseable { running = false; socket.close() }
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.UdpBeaconTest'; cd ..`
Expected: PASS (1 test). If it flakes on a machine that drops the broadcast datagram, the loopback copy still delivers it.

- [ ] **Step 5: Commit**

```bash
git add android/core/transport/src/main/kotlin/app/compote/transport/Discovery.kt \
        android/core/transport/src/main/kotlin/app/compote/transport/UdpBeacon.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/UdpBeaconTest.kt
git commit -m "feat(transport): UDP broadcast discovery beacon + Discovery interface"
```

---

### Task 8: `FileTrustStore` — persistent TOFU pins

**Files:**
- Create: `android/core/transport/src/main/kotlin/app/compote/transport/FileTrustStore.kt`
- Test: `android/core/transport/src/test/kotlin/app/compote/transport/FileTrustStoreTest.kt`

**Interfaces:**
- Consumes: `TrustStore`/`Trust` (Task 3).
- Produces: `class FileTrustStore(private val dir: java.io.File) : TrustStore` — persists each pin as a DER file named by a filesystem-safe encoding of the device_id, and reloads existing pins on construction. Same `evaluate` semantics as `InMemoryTrustStore`.

- [ ] **Step 1: Write the failing test**

`android/core/transport/src/test/kotlin/app/compote/transport/FileTrustStoreTest.kt`:
```kotlin
package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.junit.jupiter.api.Assertions.assertEquals
import java.io.File

class FileTrustStoreTest {
    @Test
    fun pinsSurviveReload(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "peer/with:odd*chars")
        FileTrustStore(dir).pin("peer/with:odd*chars", peer.certificate)
        // a fresh instance over the same dir must see the pin
        val reloaded = FileTrustStore(dir)
        assertEquals(Trust.TRUSTED, reloaded.evaluate("peer/with:odd*chars", peer.certificate))
    }

    @Test
    fun unpinRemovesFromDisk(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "p")
        val store = FileTrustStore(dir)
        store.pin("p", peer.certificate)
        store.unpin("p")
        assertEquals(Trust.UNKNOWN, FileTrustStore(dir).evaluate("p", peer.certificate))
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.FileTrustStoreTest'; cd ..`
Expected: FAIL to compile — "unresolved reference: FileTrustStore".

- [ ] **Step 3: Write the implementation**

`android/core/transport/src/main/kotlin/app/compote/transport/FileTrustStore.kt`:
```kotlin
package app.compote.transport

import java.io.File
import java.security.MessageDigest
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate

/** File-backed TOFU store. Each pin is a DER cert file named by SHA-256(deviceId). */
class FileTrustStore(private val dir: File) : TrustStore {
    private val pins = HashMap<String, X509Certificate>()
    private val ids = HashMap<String, String>() // fileKey -> deviceId (in-memory index)

    init {
        dir.mkdirs()
        val cf = CertificateFactory.getInstance("X.509")
        // index file maps fileKey -> deviceId so we can reload without leaking device_ids into names
        val index = File(dir, "index.tsv")
        if (index.exists()) {
            index.readLines().forEach { line ->
                val tab = line.indexOf('\t'); if (tab <= 0) return@forEach
                val fileKey = line.substring(0, tab); val deviceId = line.substring(tab + 1)
                val certFile = File(dir, "$fileKey.der")
                if (certFile.exists()) {
                    val cert = certFile.inputStream().use { cf.generateCertificate(it) as X509Certificate }
                    pins[deviceId] = cert; ids[fileKey] = deviceId
                }
            }
        }
    }

    private fun fileKey(deviceId: String): String {
        val h = MessageDigest.getInstance("SHA-256").digest(deviceId.toByteArray())
        return h.joinToString("") { "%02x".format(it) }
    }

    private fun rewriteIndex() {
        File(dir, "index.tsv").writeText(ids.entries.joinToString("\n") { "${it.key}\t${it.value}" })
    }

    override fun pin(deviceId: String, cert: X509Certificate) {
        val key = fileKey(deviceId)
        File(dir, "$key.der").writeBytes(cert.encoded)
        pins[deviceId] = cert; ids[key] = deviceId
        rewriteIndex()
    }

    override fun pinned(deviceId: String): X509Certificate? = pins[deviceId]

    override fun evaluate(deviceId: String, presented: X509Certificate): Trust {
        val known = pins[deviceId] ?: return Trust.UNKNOWN
        return if (known.encoded.contentEquals(presented.encoded)) Trust.TRUSTED else Trust.CHANGED
    }

    override fun unpin(deviceId: String) {
        val key = fileKey(deviceId)
        File(dir, "$key.der").delete()
        pins.remove(deviceId); ids.remove(key)
        rewriteIndex()
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd android && ./gradlew :core:transport:test --tests 'app.compote.transport.FileTrustStoreTest'; cd ..`
Expected: PASS (2 tests).

- [ ] **Step 5: Run the whole module suite (exit criterion)**

Run: `cd android && ./gradlew :core:transport:test; cd ..`
Expected: BUILD SUCCESSFUL — all tests across the 8 files pass. This is the sub-project's definition of done: a pure-JVM transport core (identity, TLS 1.3 mutual-auth with TOFU pinning, streaming framing, handshake/negotiation, connection+trust, discovery beacon, persistent pins) all verified on localhost.

- [ ] **Step 6: Commit**

```bash
git add android/core/transport/src/main/kotlin/app/compote/transport/FileTrustStore.kt \
        android/core/transport/src/test/kotlin/app/compote/transport/FileTrustStoreTest.kt
git commit -m "feat(transport): file-backed persistent trust store"
```

---

## Self-Review

**Spec coverage (against design spec §5.2 transport, §5.3 security/trust, §5.5 connection):**
- TLS 1.3 mutual auth, per-device self-signed cert → Tasks 1, 4. ✓
- TOFU pinning keyed by stable device_id; hard-fail on CHANGED (handshake-time for outgoing, app-layer for incoming) → Tasks 3, 4, 6. ✓
- Streaming length-prefixed framing → Task 2 (also closes the review's "JVM decode is single-frame" finding). ✓
- Identity exchange + capability negotiation → Task 5. ✓
- Connection lifecycle → Session with trust status → Task 6. ✓
- Discovery ladder (this sub-project delivers the UDP-broadcast rung + the `Discovery` interface) → Task 7. mDNS/`NsdManager` + manual-IP UI are later adapters (explicitly out of scope, stated). ✓
- Persistent trust across restarts → Task 8. ✓
- Deferred to later plans (correctly out of scope): Swift transport + JVM↔Swift TLS interop (2b); Android `NsdManager`/foreground-service/BLE-CDM bindings (Android app sub-project, needs SDK + emulator image); secure-storage (Keystore/Keychain) binding for private keys; cert rotation handshake.

**Placeholder scan:** No TBD/TODO; every code and command step is complete. The only conditional is the BouncyCastle version-bump fallback (Task 1 Step 2), handled the same way the Foundation handled protoc.

**Type consistency:** `DeviceIdentity(deviceId, keyPair, certificate)`, `Trust{TRUSTED,UNKNOWN,CHANGED}`, `TrustStore.{pin,pinned,evaluate,unpin}`, `Tls.sslContext`, `PinningTrustManager(trustStore, expectedDeviceId)`, `FrameStream.{read,write}`, `Handshake.{exchange,negotiate}`, `Connection.establish → Session(peer, negotiated, trust)`, `Discovery.browse`, `UdpBeacon.{advertise,browse}`, `DiscoveredPeer(deviceId, host, port)` — names are consistent across all tasks that reference them.

**Known environment note:** all tasks are pure JVM and run under the existing Temurin 25 / Gradle 9.3.0 toolchain; no Android SDK, emulator, or Apple frameworks are required for this sub-project.
