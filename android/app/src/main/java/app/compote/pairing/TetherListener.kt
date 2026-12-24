package app.compote.pairing

import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.PinningTrustManager
import app.compote.transport.Session
import app.compote.transport.Tls
import app.compote.transport.Trust
import app.compote.transport.TrustStore
import android.util.Log
import java.net.InetAddress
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
 * dial. As the phone's FIRST inbound listener its attack surface is minimized on two axes:
 *
 * 1. **Bound to the tether interface only** ([bindAddress] — the phone's `192.168.42.x` address), NEVER
 *    the wildcard `0.0.0.0`. The socket is therefore unreachable from Wi-Fi/LAN. If no tether IP is
 *    known ([bindAddress] == null) the listener refuses to arm — no tether means nothing to bind to,
 *    and it self-corrects when USB is unplugged (a later re-arm has no address to bind).
 *
 * 2. **Trust-only, no pairing state machine on this path.** Each accepted socket runs
 *    [Connection.establish] (mTLS + `Identity` exchange + `trustStore.evaluate` ONLY) and is adopted
 *    (handed to [onReady]) ONLY when `trust == TRUSTED` (pinned + DER match). An UNKNOWN or CHANGED peer
 *    is DROPPED at the handshake timeout — the responder pairing choreography is NEVER entered, so
 *    nonce_r is never revealed and a stranger can occupy a worker for ~15s, not the ~120s pairing
 *    window. The USB path NEVER re-pairs or pins; pairing happens solely through the QR/SAS flow. This
 *    confines the inbound exposure to the already-pinned Mac, matching the security-review requirement.
 *
 * Lifecycle: [start] is idempotent (a second call while running is a no-op); [close] is idempotent,
 * unblocks the parked `accept()` by closing the server socket, and joins the accept thread so no
 * socket/thread accumulates across USB up/down cycles.
 */
class TetherListener(
    private val identity: DeviceIdentity,
    private val store: TrustStore,
    private val localIdentity: Identity,
    /** The tether-interface IP to bind (the phone's `192.168.42.x`). Null → not tethered → do not arm. */
    private val bindAddress: String?,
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

    /** The bound local address — the tether-interface IP ([bindAddress]), NOT the wildcard, so the
     *  socket is unreachable from Wi-Fi/LAN. Null before [start] or when the listener refused to arm. */
    val boundAddress: java.net.InetAddress? get() = serverSocket?.inetAddress

    /** True while the accept loop is live. */
    val isRunning: Boolean get() = started.get() && !closed.get()

    /** Binds the TLS server socket to the tether IP and starts the accept loop. Idempotent. Refuses to
     *  arm (no-op) when there is no tether address to bind to. */
    fun start() {
        // No tether IP → not tethered → nothing to bind → do not arm (self-correcting on unplug).
        val host = bindAddress ?: return
        if (!started.compareAndSet(false, true)) return
        val ss = try {
            val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = null))
            (ctx.serverSocketFactory.createServerSocket() as SSLServerSocket).apply {
                reuseAddress = true
                needClientAuth = true
                enabledProtocols = arrayOf("TLSv1.3")
                // Bind ONLY to the tether-interface address: the socket is reachable over the USB link
                // but NOT from Wi-Fi/LAN, shrinking the inbound attack surface to the cable.
                bind(InetSocketAddress(InetAddress.getByName(host), port))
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
            // Trust-only path: establish() does mTLS + Identity exchange + trustStore.evaluate ONLY. It
            // NEVER enters the pairing state machine, so nonce_r is never revealed and the socket timeout
            // is never raised to the ~120s pairing window — a non-trusted peer is bounded to ~15s.
            val session = Connection.establish(socket, localIdentity, store)
            if (session.trust == Trust.TRUSTED) {
                // Already-pinned peer (pinned + DER match) → adopt, with the same read idle-deadline as a
                // Wi-Fi session so a dead link is noticed (both ends send a keepalive every 25 s).
                runCatching { socket.soTimeout = PeerDial.SESSION_READ_IDLE_MS }
                onReady(socket, session)
            } else {
                // PINNED-ONLY: an UNKNOWN or CHANGED peer is dropped IMMEDIATELY — never paired, never
                // pinned. Pairing happens only through the QR/SAS flow, never over this listener.
                closeQuietly(socket)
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
