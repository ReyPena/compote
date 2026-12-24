package app.compote.pairing

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.Established
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PinningTrustManager
import app.compote.transport.Tls
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

/**
 * A minimal MULTI-accept TLS "Mac" for the [PairingViewModel] real-dial tests. Unlike [LoopbackPairing]
 * (single accept, scenario-driven), this keeps an accept loop running so the same peer can be paired
 * (accept #1, SAS auto-confirm) and then RECONNECTED (accept #2, an already-pinned `.ready` handshake)
 * — exactly what the direct-dial reconnect path needs. Real `SSLServerSocket` on 127.0.0.1; the app is
 * the genuine initiator over a real socket.
 */
class TestMacResponder(
    val displayName: String = "Test Mac",
    /** False models a Mac whose user never answers the code prompt. */
    private val autoConfirm: Boolean = true,
) {
    private val identity = DeviceIdentity.generate(deviceId = "test-mac-${System.nanoTime()}")
    private val store = InMemoryTrustStore()
    private val running = AtomicBoolean(true)
    private var server: SSLServerSocket? = null
    private val accepted = CopyOnWriteArrayList<SSLSocket>()

    val deviceId: String get() = identity.deviceId
    val port: Int get() = server?.localPort ?: 0

    private fun proto(): Identity =
        Identity.newBuilder()
            .setDeviceId(identity.deviceId)
            .setDisplayName(displayName)
            .setDeviceType(DeviceType.DEVICE_TYPE_DESKTOP)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf("compote.pairing"))
            .addAllOutgoingCapabilities(listOf("compote.pairing", "battery", "ping"))
            .build()

    fun start(): TestMacResponder {
        val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = null))
        val ss = (ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket).apply {
            needClientAuth = true
            enabledProtocols = arrayOf("TLSv1.3")
            soTimeout = 30_000
        }
        server = ss
        thread(name = "test-mac-responder", isDaemon = true) {
            while (running.get()) {
                val sock = try {
                    ss.accept() as SSLSocket
                } catch (_: Throwable) {
                    break
                }
                accepted.add(sock)
                thread(name = "test-mac-conn", isDaemon = true) { serveOne(sock) }
            }
        }
        return this
    }

    /** Connections accepted so far (pair, then one per reconnect). */
    val acceptedCount: Int get() = accepted.size

    /** The link drops: every accepted socket closes, the listener stays up. */
    fun dropConnections() = accepted.forEach { runCatching { it.soTimeout = 100; it.close() } }

    private fun serveOne(sock: SSLSocket) {
        runCatching {
            sock.enabledProtocols = arrayOf("TLSv1.3")
            when (val est = Connection.establishOrPair(sock, identity, proto(), store)) {
                is Established.NeedsPairing -> if (autoConfirm) est.pending.confirm()
                is Established.Ready -> {
                    // Reconnect: keep the socket alive briefly so the initiator adopts a live session.
                    runCatching { Thread.sleep(1_500) }
                }
            }
        }
    }

    fun close() {
        running.set(false)
        runCatching { server?.close() }
        accepted.forEach { runCatching { it.close() } }
    }
}
