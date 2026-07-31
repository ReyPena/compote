package app.compote.session

/**
 * Decides whether a freshly-built (post-pair or reconnect) session may still be ADOPTED, given the
 * fence captured when the attempt started. It is stale — and the caller MUST tear the just-built
 * channel down instead of adopting it (no state revert, no battery re-register) — if the user has
 * since Disconnected ([userDisconnected]) or a newer attempt superseded it ([capturedGen] !=
 * [currentGen]). Pure so the Disconnect-during-reconnect race is unit-testable off-device.
 */
fun sessionIsStale(userDisconnected: Boolean, capturedGen: Int, currentGen: Int): Boolean =
    userDisconnected || capturedGen != currentGen

/**
 * P2-10: whether an INBOUND (USB-tether) dial may be adopted right now. It may ONLY when there is no
 * live OR pending session — i.e. the state is neither [ConnectionState.CONNECTED] (a session is live)
 * nor [ConnectionState.CONNECTING] (a Wi-Fi reconnect is mid-flight and about to adopt), and the user
 * has not Disconnected. Rejecting on CONNECTING (not just CONNECTED) closes the tether-in vs
 * Wi-Fi-reconnect double-adopt race: a mid-flight reconnect and a USB dial can otherwise both
 * `buildSession` → `coordinator.connected` twice. Pure so the race is unit-testable off-device.
 */
fun shouldAdoptInbound(userDisconnected: Boolean, state: ConnectionState): Boolean =
    !userDisconnected &&
        state != ConnectionState.CONNECTED &&
        state != ConnectionState.CONNECTING

/**
 * Owns the phone's post-pairing [ConnectionState] and the live [SessionChannel], and drives every
 * legal transition through [ConnectionStateMachine]. Deliberately holds NO trust store: a
 * [disconnect] (or a liveness [onDrop]) only ends the live session and moves to
 * [ConnectionState.PAIRED_OFFLINE] — the pin is NEVER touched (that is Forget/unpair's job). This
 * class is Android-free so the disconnect-keeps-pin and drop→paired-offline behaviours are
 * unit-testable on the JVM.
 */
class ConnectionCoordinator(private val onState: (ConnectionState) -> Unit) {
    @Volatile
    var state: ConnectionState = ConnectionState.PAIRED_OFFLINE
        private set

    @Volatile
    var channel: SessionChannel? = null
        private set

    /** A session is being established → CONNECTING. */
    @Synchronized
    fun connecting() {
        moveTo(ConnectionState.CONNECTING)
    }

    /** A session came up → CONNECTED, adopting [channel] as the live control channel. */
    @Synchronized
    fun connected(channel: SessionChannel) {
        this.channel?.let { runCatching { it.close() } }
        this.channel = channel
        if (state == ConnectionState.PAIRED_OFFLINE || state == ConnectionState.OFFLINE) {
            moveTo(ConnectionState.CONNECTING)
        }
        moveTo(ConnectionState.CONNECTED)
    }

    /**
     * User-initiated Disconnect: cleanly ends the live session and goes paired-offline. STAYS paired
     * (no trust-store mutation here or anywhere in this class).
     */
    @Synchronized
    fun disconnect() {
        val c = channel
        channel = null
        c?.close()
        moveTo(ConnectionState.PAIRED_OFFLINE)
    }

    /** Liveness: the session dropped (socket EOF/error). The channel already closed itself. */
    @Synchronized
    fun onDrop() {
        channel = null
        moveTo(ConnectionState.PAIRED_OFFLINE)
    }

    private fun moveTo(target: ConnectionState) {
        if (state == target) return
        state = if (ConnectionStateMachine.canTransition(state, target)) {
            ConnectionStateMachine.transition(state, target)
        } else {
            target // defensive: never wedge on an unexpected prior state
        }
        onState(state)
    }
}
