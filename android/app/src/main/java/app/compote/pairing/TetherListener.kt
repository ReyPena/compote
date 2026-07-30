package app.compote.pairing

import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.Established
import app.compote.transport.PinningTrustManager
import app.compote.transport.Session
import app.compote.transport.Tls
import app.compote.transport.TrustStore
import android.util.Log
import java.net.InetSocketAddress
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

private const val TAG = "TetherListener"

/**
 * The phone's INBOUND mutual-TLS listener for the USB-tethering transport
 * (docs/superpowers/plans/2026-07-30-usb-tethering.md, Task 2).
 *
 * Over Wi-Fi the phone is the dialer ([PeerDial]) and the Mac is the server. Over USB the phone is the
 * network gateway (`192.168.42.129`), so the Mac dials the phone; this class is the accepter for that
 * dial. It binds an [SSLServerSocket] on the **wildcard address** (`0.0.0.0`) so the SAME listener is
 * reachable on EVERY interface — the USB-tether link as well as Wi-Fi — and a dial over the USB subnet
 * is accepted exactly like one over Wi-Fi.
 *
 * PINNED-ONLY, no new trust path: each accepted socket runs [Connection.establishOrPair] in the
 * RESPONDER role against the app's persistent identity + real trust store, and ONLY an
 * [Established.Ready] (already-TRUSTED / pinned peer) outcome is adopted (handed to [onReady]). An
 * [Established.NeedsPairing] outcome (an unknown OR identity-changed peer) is DROPPED — the USB path
 * NEVER re-pairs or pins. Pairing continues to happen solely through the QR/SAS flow. This confines the
 * inbound exposure to the already-pinned Mac, matching the security-review requirement in the plan.
 *
 * Lifecycle: [start] is idempotent (a second call while running is a no-op); [close] is idempotent,
 * unblocks the parked `accept()` by closing the server socket, and joins the accept thread so no
 * socket/thread accumulates across USB up/down cycles.
 */
class TetherListener(
    private val identity: DeviceIdentity,
    private val store: TrustStore,
    private val localIdentity: Identity,
    private val port: Int = USB_TETHER_PORT,
    private val handshakeTimeoutMs: Int = HANDSHAKE_TIMEOUT_MS,
    /** Invoked (off the caller's thread) with a live, adopted socket once a PINNED peer is Ready. The
     *  callback OWNS the socket (must build a session over it or close it). */
    private val onReady: (SSLSocket, Session) -> Unit,
) : AutoCloseable {
    private val started = AtomicBoolean(false)
    private val closed = AtomicBoolean(false)

    @Volatile private var serverSocket: SSLServerSocket? = null
    @Volatile private var acceptThread: Thread? = null

    // Handshake each accepted connection off the accept loop so one slow/hostile peer can't stall the
    // next dial. Bounded + daemon so it never keeps the process alive or grows without limit.
    private val workers = Executors.newFixedThreadPool(2) { r ->
        Thread(r, "tether-responder").apply { isDaemon = true }
    }

    /** The bound port (valid after [start]); the Mac dials `192.168.42.129:<this>`. -1 before bind. */
    val boundPort: Int get() = serverSocket?.localPort ?: -1

    /** The bound local address — the wildcard `0.0.0.0` (`isAnyLocalAddress`), so ALL interfaces (incl.
     *  the USB-tether link) accept the dial. Null before [start]. */
    val boundAddress: java.net.InetAddress? get() = serverSocket?.inetAddress

    /** True while the accept loop is live. */
    val isRunning: Boolean get() = started.get() && !closed.get()

    /** Binds the wildcard TLS server socket and starts the accept loop. Idempotent. */
    fun start() {
        if (!started.compareAndSet(false, true)) return
        val ss = try {
            val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = null))
            (ctx.serverSocketFactory.createServerSocket() as SSLServerSocket).apply {
                reuseAddress = true
                needClientAuth = true
                enabledProtocols = arrayOf("TLSv1.3")
                // Bind to the wildcard address (all interfaces): a null host in InetSocketAddress binds
                // 0.0.0.0, so the listener is reachable on the USB-tether link and Wi-Fi alike.
                bind(InetSocketAddress(null as java.net.InetAddress?, port))
            }
        } catch (t: Throwable) {
            Log.w(TAG, "bind failed on port $port")
            started.set(false)
            return
        }
        serverSocket = ss
        acceptThread = thread(name = "tether-accept", isDaemon = true) { acceptLoop(ss) }
    }

    private fun acceptLoop(ss: SSLServerSocket) {
        while (!closed.get()) {
            val socket = try {
                ss.accept() as SSLSocket
            } catch (t: Throwable) {
                if (closed.get()) return // close() shut the server socket → normal teardown
                continue
            }
            runCatching { workers.execute { handle(socket) } }
                .onFailure { runCatching { socket.close() } } // pool rejected (closing) → drop
        }
    }

    private fun handle(socket: SSLSocket) {
        try {
            socket.enabledProtocols = arrayOf("TLSv1.3")
            socket.soTimeout = handshakeTimeoutMs
            when (val est = Connection.establishOrPair(socket, identity, localIdentity, store)) {
                is Established.Ready -> {
                    // Already-pinned peer → adopt. Blocking reads for the persistent session loop.
                    runCatching { socket.soTimeout = 0 }
                    onReady(socket, est.session)
                }
                is Established.NeedsPairing -> {
                    // PINNED-ONLY: an unknown/changed peer over the USB path is NEVER paired here. Drop
                    // it — pairing happens only through the QR/SAS flow, never over this listener.
                    closeQuietly(socket)
                }
            }
        } catch (t: Throwable) {
            closeQuietly(socket)
        }
    }

    private fun closeQuietly(socket: SSLSocket) {
        runCatching { socket.soTimeout = CLOSE_TIMEOUT_MS }
        runCatching { socket.close() }
    }

    /** Idempotent teardown: stop accepting, unblock the parked accept, join the thread, stop workers. */
    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        runCatching { serverSocket?.close() } // unblocks accept()
        acceptThread?.let { runCatching { it.join(2000) } }
        acceptThread = null
        workers.shutdownNow()
        serverSocket = null
    }

    companion object {
        /**
         * Fixed, well-known TCP port the phone listens on for the USB-tether transport. A fixed port is
         * required because mDNS/Bonjour may not traverse the RNDIS link, so the Mac dials the gateway
         * directly at `192.168.42.129:<this>` (the macOS USB dialer, Task 1, must target the same port).
         * In the IANA dynamic/private range (49152–65535) to avoid collisions.
         */
        const val USB_TETHER_PORT: Int = 51780

        /** Bounded TLS handshake + Identity/trust exchange read on an accepted socket. */
        const val HANDSHAKE_TIMEOUT_MS: Int = 15_000

        /** Upper bound on a rejected socket's duplex-close `close_notify` drain (avoids a parked close). */
        const val CLOSE_TIMEOUT_MS: Int = 500
    }
}
