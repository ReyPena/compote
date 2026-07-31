package app.compote.pairing

import app.compote.session.ConnectionState

/**
 * The steady-state actions a Known Devices row can offer (this task). Mutually-exclusive by state:
 * [RECONNECT] only while offline, [DISCONNECT] only while a live link is up; [FORGET] is always
 * available and is the ONLY action that unpairs. Mirrors the affordances on the connected /
 * known-device screen ([ConnectedDeviceScreen]) so the two surfaces stay 1:1.
 */
enum class KnownDeviceAction { RECONNECT, DISCONNECT, FORGET }

/**
 * A single Known Devices list row: the remembered peer's friendly [displayName], its hardware [model]
 * when known (null → omitted), the live [statusKind] + [statusLabel] drawn with the SAME status system
 * as the connected screen (glyph + color + label, never color-alone), and the [actions] available in
 * the current connection state. [deviceId] is the stable pin key (never shown) kept for a stable list key.
 */
data class KnownDeviceRow(
    val deviceId: String,
    val displayName: String,
    val model: String?,
    val statusKind: StatusKind,
    val statusLabel: String,
    val actions: List<KnownDeviceAction>,
)

/**
 * Pure mapping from the single-device roster ([RememberedDevice], 0 or 1) + the live [state] to the
 * Known Devices list. Rendering the single-device store as a LIST keeps the UX reading as "known
 * devices" and future-proofs it, while persistence stays single-device (no multi-pairing re-architecture).
 *
 * The live status mirrors [ConnectedDeviceScreen] EXACTLY: CONNECTED → green "Connected"; CONNECTING →
 * amber "Reconnecting"; anything else → gray "<name> · offline". Actions follow [showReconnect]
 * (offline → Reconnect) and the live-link check (connected/connecting → Disconnect); Forget is always
 * offered. Android-free so the mapping is unit-lockable off-device.
 */
internal fun knownDeviceRows(
    remembered: RememberedDevice?,
    state: ConnectionState,
    model: String? = null,
): List<KnownDeviceRow> {
    val device = remembered ?: return emptyList()
    val connected = state == ConnectionState.CONNECTED
    val connecting = state == ConnectionState.CONNECTING
    val kind = when {
        connected -> StatusKind.CONNECTED
        connecting -> StatusKind.CONNECTING
        else -> StatusKind.OFFLINE
    }
    val label = when {
        connected -> "Connected"
        connecting -> "Reconnecting"
        else -> "${device.displayName} · offline"
    }
    val actions = buildList {
        if (showReconnect(state)) add(KnownDeviceAction.RECONNECT)
        if (connected || connecting) add(KnownDeviceAction.DISCONNECT)
        add(KnownDeviceAction.FORGET)
    }
    return listOf(
        KnownDeviceRow(
            deviceId = device.deviceId,
            displayName = device.displayName,
            model = model?.takeIf { it.isNotBlank() },
            statusKind = kind,
            statusLabel = label,
            actions = actions,
        ),
    )
}
