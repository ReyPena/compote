package app.compote.session

import android.content.Context
import android.os.Build
import android.provider.Settings
import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity

/** Capability ids this app advertises/negotiates (PROTOCOL.md §4). */
object Capabilities {
    /** The pairing control capability (always present). */
    const val PAIRING: String = "compote.pairing"

    /** Live battery reporting; advertised OUTGOING (the phone sends, the Mac receives). */
    const val BATTERY: String = "battery"

    /** Connection-health / liveness echo (PROTOCOL.md §8.1). Canonical bare id `ping` (NOT
     *  `compote.ping`); always advertised so the Mac's "Connection health" row reads Active. */
    const val PING: String = "ping"
}

/**
 * Static, display-only device metadata sent in [Identity] at the handshake (never a trust input —
 * trust remains the pinned leaf cert + device_id). [displayName] is a human label, [manufacturer]/
 * [model] the OEM + hardware model. Pure/Android-free so the [Identity] build is unit-testable.
 */
data class DeviceMetadata(
    val displayName: String,
    val manufacturer: String,
    val model: String,
)

/**
 * Builds the outgoing [Identity] the phone announces post-TLS. Populates the static metadata
 * ([DeviceMetadata]) plus [DeviceType.DEVICE_TYPE_PHONE] and the negotiated capability sets. Pure and
 * Android-free (takes a plain [deviceId] + [meta]) so the population is unit-testable on the JVM.
 */
fun buildLocalIdentity(
    deviceId: String,
    meta: DeviceMetadata,
    incoming: List<String> = listOf(Capabilities.PAIRING),
    outgoing: List<String> = listOf(Capabilities.PAIRING, Capabilities.BATTERY),
): Identity =
    Identity.newBuilder()
        .setDeviceId(deviceId)
        .setDisplayName(meta.displayName)
        .setManufacturer(meta.manufacturer)
        .setModel(meta.model)
        .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
        .setProtocolVersion(1)
        .addAllIncomingCapabilities(incoming)
        .addAllOutgoingCapabilities(outgoing)
        .build()

/**
 * Reads this device's display metadata. Prefers the user's chosen device name
 * ([Settings.Global.DEVICE_NAME], e.g. "Rey's Pixel 8"); falls back to a "Manufacturer Model" label
 * and finally to [Build.MODEL] so [DeviceMetadata.displayName] is never blank.
 */
fun deviceMetadata(context: Context): DeviceMetadata {
    val chosen = runCatching {
        Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)
    }.getOrNull()?.trim().orEmpty()
    val manufacturer = Build.MANUFACTURER.orEmpty()
    val model = Build.MODEL.orEmpty()
    val display = when {
        chosen.isNotEmpty() -> chosen
        manufacturer.isNotEmpty() && model.isNotEmpty() ->
            "${manufacturer.replaceFirstChar { it.uppercase() }} $model"
        model.isNotEmpty() -> model
        else -> "Android phone"
    }
    return DeviceMetadata(displayName = display, manufacturer = manufacturer, model = model)
}
