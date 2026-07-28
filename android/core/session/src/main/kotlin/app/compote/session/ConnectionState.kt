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
