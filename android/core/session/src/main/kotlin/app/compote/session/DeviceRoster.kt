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
