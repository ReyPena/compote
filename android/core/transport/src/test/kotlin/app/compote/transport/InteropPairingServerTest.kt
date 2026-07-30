package app.compote.transport

import app.compote.protocol.gen.Battery
import app.compote.protocol.gen.Clipboard
import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Identity
import app.compote.protocol.gen.Notification
import app.compote.protocol.gen.NotificationAction
import app.compote.protocol.gen.NotificationRemoved
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import java.io.File
import java.net.DatagramSocket
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.security.cert.X509Certificate
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Cross-language integration rig, Phase B: the JVM side plays the pairing **responder** (mutual-TLS
 * server); the real Swift `CompoteTransport` initiator (`InteropPairingClientTests.swift`) is the
 * peer. Both start with EMPTY trust stores.
 *
 * Sequence proven over one live cross-language TLS link:
 *  1. discover — a real `UdpBeacon` advertise→browse round-trip on loopback (evidence the beacon
 *     works), then the discovered endpoint is handed to the Swift side via `discovery.txt` (the
 *     cross-language discovery hop is a documented loopback shim, logged as such).
 *  2. SAS pair — `Connection.establishOrPair` (responder) runs the §5.1 commit-then-reveal exchange;
 *     the derived grouped SAS is written to `jvm-sas.txt` for the harness to assert byte-identical
 *     to the Swift-derived `swift-sas.txt`. `confirm()` → PINNED on both sides.
 *  3. reconnect — a second accept over the now-populated store → `Established.Ready`, no pairing.
 *  4. capability exchange (from the Identity exchange) + a Ping (received) / Battery (sent) round-trip.
 *
 * Gated on `COMPOTE_INTEROP_DIR` so it is inert under a normal `./gradlew :core:transport:test`.
 */
@EnabledIfEnvironmentVariable(named = "COMPOTE_INTEROP_DIR", matches = ".+")
class InteropPairingServerTest {

    private val serverId = "jvm-pair-server"
    private val clientId = "swift-pair-client"

    private fun log(msg: String) = println("[jvm-pair] $msg")

    private fun writeAtomic(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        tmp.writeBytes(bytes)
        check(tmp.renameTo(target)) { "atomic rename failed for ${target.absolutePath}" }
    }

    @Test
    fun sasPairReconnectAndSession() {
        val dir = File(System.getenv("COMPOTE_INTEROP_DIR"))
        require(dir.isDirectory) { "COMPOTE_INTEROP_DIR is not a directory: $dir" }

        val identity = DeviceIdentity.generate(deviceId = serverId)
        val store = InMemoryTrustStore() // EMPTY: unpinned first contact.

        val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = clientId))
        val ss = ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true
        ss.enabledProtocols = arrayOf("TLSv1.3")
        ss.soTimeout = 120_000
        val port = ss.localPort

        // Local Identity: incoming/outgoing chosen so negotiation with the Swift peer yields
        // {battery, ping} on both sides. display-only device metadata (§4) is set here so the
        // harness can prove it round-trips byte-exact to the Swift peer after the handshake.
        val local = Identity.newBuilder()
            .setDeviceId(serverId)
            .setDisplayName("Rey's Mac Studio")
            .setDeviceType(DeviceType.DEVICE_TYPE_DESKTOP)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf("ping"))
            .addAllOutgoingCapabilities(listOf("battery"))
            .setManufacturer("Apple")
            .setModel("Mac14,13")
            .build()

        // --- Stage 1: discover — real UdpBeacon advertise->browse loopback round-trip -----------
        val udpPort = DatagramSocket(0).use { it.localPort }
        val beacon = UdpBeacon(udpPort)
        val discovered = CompletableFuture<DiscoveredPeer>()
        val browseHandle = beacon.browse { peer ->
            if (peer.deviceId == serverId && !discovered.isDone) discovered.complete(peer)
        }
        val advHandle = beacon.advertise(serverId, port)
        val self = discovered.get(20, TimeUnit.SECONDS)
        check(self.port == port) { "beacon round-trip port mismatch: ${self.port} != $port" }
        advHandle.close(); browseHandle.close()
        log("discover: UdpBeacon advertise->browse loopback round-trip OK (deviceId=$serverId port=$port)")
        log("discover: cross-language hop handed via discovery.txt (documented loopback shim)")

        // Readiness signal LAST: publish the endpoint only once listening + beacon proven.
        writeAtomic(File(dir, "discovery.txt"), "$serverId:127.0.0.1:$port".toByteArray())

        ss.use {
            // --- Stage 2: SAS pair --------------------------------------------------------------
            // NOTE: as responder, establishOrPair BLOCKS inside Pairing.responder reading the
            // initiator's nonce reveal, so it only returns once the Swift side has confirmed.
            var sas: String
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val est = Connection.establishOrPair(socket, identity, local, store)
                require(est is Established.NeedsPairing) { "expected NeedsPairing on first contact, got $est" }
                sas = requireNotNull(est.pending.sasCode) { "SAS path must expose a grouped code" }
                writeAtomic(File(dir, "jvm-sas.txt"), sas.toByteArray())
                val result = est.pending.confirm()
                assertEquals(PairingResult.PINNED, result, "JVM side must PIN after mutual confirm")
                val presented = socket.session.peerCertificates.first() as X509Certificate
                assertEquals(Trust.TRUSTED, store.evaluate(clientId, presented),
                    "peer cert must be pinned+trusted after confirm")
                log("SAS pair: PINNED (sas=$sas)")
            }

            // --- Stage 3: reconnect (store now populated → no pairing) --------------------------
            var negotiated: Set<String>
            var pingMsg: String
            var peerDisplay: String
            var peerManufacturer: String
            var peerModel: String
            var notifDismissKey: String
            var notifDismissAction: String
            var clipRecvText: String
            var clipRecvAtMs: Long
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val est = Connection.establishOrPair(socket, identity, local, store)
                require(est is Established.Ready) { "expected Ready on reconnect (no re-pairing), got $est" }
                assertEquals(Trust.TRUSTED, est.session.trust, "reconnect must be TRUSTED")
                negotiated = est.session.negotiated
                assertEquals(setOf("battery", "ping"), negotiated, "negotiated capabilities")
                log("reconnect: Ready TRUSTED negotiated=${negotiated.sorted()}")

                // --- Stage 4a: device-metadata round-trip (§4) ----------------------------------
                // The Swift peer's display-only Identity metadata must arrive byte-exact.
                val peer = est.session.peer
                peerDisplay = peer.displayName
                peerManufacturer = peer.manufacturer
                peerModel = peer.model
                assertEquals("Rey's Pixel 8", peerDisplay, "peer display_name round-trip")
                assertEquals("Google", peerManufacturer, "peer manufacturer round-trip")
                assertEquals("Pixel 8", peerModel, "peer model round-trip")
                log("metadata: peer display='$peerDisplay' mfr='$peerManufacturer' model='$peerModel'")

                // --- Stage 4b: ping (received) / battery (sent) ---------------------------------
                val pingEnv = FrameStream.read(socket.inputStream)
                    ?: error("peer closed before sending Ping")
                require(pingEnv.hasPing()) { "expected Ping, got ${pingEnv.bodyCase}" }
                pingMsg = pingEnv.ping.message
                // low is an independent OS-reported display hint (NOT derived from level); send it
                // as a non-default true so the harness proves the bit round-trips as sent.
                FrameStream.write(
                    socket.outputStream,
                    Envelope.newBuilder().setProtocolVersion(1)
                        .setBattery(Battery.newBuilder().setLevel(77).setCharging(true).setLow(true))
                        .build(),
                )
                assertEquals("compote-interop-ping", pingMsg)
                log("session: recv Ping='$pingMsg', sent Battery=77/charging/low")

                // --- Stage 4c: notification mirroring (§8.5) ------------------------------------
                // JVM (phone role) mirrors a Notification + a NotificationRemoved to Swift; both
                // carry known field values the Swift side asserts byte-exact. Then Swift acts on
                // the mirror by sending a NotificationAction{key, ACTION_DISMISS} back, which the
                // JVM asserts here (matching key + DISMISS action).
                FrameStream.write(
                    socket.outputStream,
                    Envelope.newBuilder().setProtocolVersion(1)
                        .setNotification(
                            Notification.newBuilder()
                                .setKey("notif-key-42")
                                .setAppName("Messages")
                                .setPackageName("com.google.android.apps.messaging")
                                .setTitle("Mom")
                                .setText("Dinner at 7pm")
                                .setPostedAtMs(1722355200000L)
                                .setDismissible(true)
                                .setCategory("msg"),
                        )
                        .build(),
                )
                FrameStream.write(
                    socket.outputStream,
                    Envelope.newBuilder().setProtocolVersion(1)
                        .setNotificationRemoved(NotificationRemoved.newBuilder().setKey("notif-key-7"))
                        .build(),
                )
                val actEnv = FrameStream.read(socket.inputStream)
                    ?: error("peer closed before sending NotificationAction")
                require(actEnv.hasNotificationAction()) { "expected NotificationAction, got ${actEnv.bodyCase}" }
                notifDismissKey = actEnv.notificationAction.key
                notifDismissAction = actEnv.notificationAction.action.name
                assertEquals("notif-key-42", notifDismissKey, "NotificationAction key must match the mirrored notification")
                assertEquals(NotificationAction.Action.ACTION_DISMISS, actEnv.notificationAction.action,
                    "NotificationAction must be ACTION_DISMISS")
                log("notif: sent Notification(key=notif-key-42)+Removed(key=notif-key-7), recv Action=$notifDismissAction key=$notifDismissKey")

                // --- Stage 4d: clipboard round-trip (§8.6) --------------------------------------
                // JVM (phone role) sends a Clipboard{text, at_ms} with known values; the Swift side
                // asserts it byte-exact. Swift then sends its own Clipboard back, which the JVM
                // asserts here byte-exact (text + at_ms), proving the bidirectional round-trip.
                FrameStream.write(
                    socket.outputStream,
                    Envelope.newBuilder().setProtocolVersion(1)
                        .setClipboard(
                            Clipboard.newBuilder()
                                .setText("copy from phone ✂️")
                                .setAtMs(1722355260000L),
                        )
                        .build(),
                )
                val clipEnv = FrameStream.read(socket.inputStream)
                    ?: error("peer closed before sending Clipboard")
                require(clipEnv.hasClipboard()) { "expected Clipboard, got ${clipEnv.bodyCase}" }
                clipRecvText = clipEnv.clipboard.text
                clipRecvAtMs = clipEnv.clipboard.atMs
                assertEquals("copy from mac", clipRecvText, "Clipboard text must round-trip byte-exact")
                assertEquals(1722355320000L, clipRecvAtMs, "Clipboard at_ms must round-trip byte-exact")
                log("clip: sent Clipboard(phone), recv Clipboard text='$clipRecvText' at_ms=$clipRecvAtMs")
            }

            writeAtomic(
                File(dir, "jvm-result.txt"),
                ("sas-pair=PINNED\n" +
                    "sas=$sas\n" +
                    "reconnect-trust=TRUSTED\n" +
                    "negotiated=${negotiated.sorted().joinToString(",")}\n" +
                    "peer-display=$peerDisplay\n" +
                    "peer-manufacturer=$peerManufacturer\n" +
                    "peer-model=$peerModel\n" +
                    "ping-recv=$pingMsg\n" +
                    "battery-sent=77/true/true\n" +
                    "notif-sent=notif-key-42/notif-key-7\n" +
                    "notif-dismiss=$notifDismissKey/$notifDismissAction\n" +
                    "clip-sent=copy from phone ✂️/1722355260000\n" +
                    "clip-recv=$clipRecvText/$clipRecvAtMs\n").toByteArray(),
            )
            assertTrue(store.pinned(clientId) != null, "client must remain pinned")
        }
    }
}
