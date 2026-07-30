package app.compote.pairing

import android.content.Context
import app.compote.session.ConnectionState
import java.io.File

/**
 * A remembered (paired) peer, persisted so a relaunch can show the device immediately — its friendly
 * [displayName] — and auto-reconnect to it BEFORE any discovery/dial completes. [deviceId] is the
 * stable pin key (never shown); [lastSeenEpochMs] is a best-effort "last connected" timestamp. This
 * is a convenience mirror of the trust store's pin: the pin is the source of truth for *trust*; this
 * record just remembers the human-facing identity + last-seen so the known-device screen is instant.
 */
data class RememberedDevice(
    val deviceId: String,
    val displayName: String,
    val lastSeenEpochMs: Long,
)

/**
 * Pure launch-routing decision (task §1): skip onboarding into the known-device screen (which then
 * auto-reconnects) ONLY when the roster remembers a device AND the trust store actually still holds
 * its pin ([isPinned]). Routing off the REAL paired state — not the roster file alone — means an
 * external data clear, a partial roster-file loss, or a DEBUG-loopback phantom (roster present, no
 * pin) correctly onboards instead of stranding the user on a known-device that can never reconnect
 * (reconnect is `.ready`/pinned-only). First-run (no remembered device) onboards. Android-free so
 * the routing is unit-testable off-device.
 */
internal fun launchScreen(remembered: RememberedDevice?, isPinned: Boolean): PairingScreen =
    if (remembered != null && isPinned) PairingScreen.KNOWN_DEVICE else PairingScreen.WELCOME

/**
 * Whether the known-device screen offers **Reconnect** (task §3): only when NOT currently connected
 * or connecting — i.e. the remembered device is offline. Pure so the affordance is unit-testable.
 */
internal fun showReconnect(state: ConnectionState): Boolean =
    state == ConnectionState.PAIRED_OFFLINE || state == ConnectionState.OFFLINE

/**
 * Encodes a [RememberedDevice] to a single TSV line: `lastSeen \t deviceId \t displayName`. The
 * [deviceId] is guaranteed free of control chars (the trust store enforces it); the [displayName] is
 * the free-form Mac computer name, so any tab/newline in it is collapsed to a space to keep the
 * one-line format unambiguous (a human label never legitimately contains them).
 */
internal fun encodeRememberedDevice(d: RememberedDevice): String {
    val name = d.displayName.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ')
    return "${d.lastSeenEpochMs}\t${d.deviceId}\t$name"
}

/** Parses a line written by [encodeRememberedDevice]; null for absent / blank / malformed input. */
internal fun decodeRememberedDevice(line: String?): RememberedDevice? {
    val s = line?.trim().orEmpty()
    if (s.isEmpty()) return null
    val parts = s.split('\t', limit = 3)
    if (parts.size < 3) return null
    val ts = parts[0].toLongOrNull() ?: return null
    val id = parts[1]
    if (id.isEmpty()) return null
    return RememberedDevice(deviceId = id, displayName = parts[2], lastSeenEpochMs = ts)
}

/**
 * File-backed single-device roster store (task §2). Persists the remembered peer so the known-device
 * screen renders instantly on relaunch. File-backed (not SharedPreferences) to mirror the existing
 * [IdentityStore]/[app.compote.transport.FileTrustStore] pattern and stay JVM-testable with a temp
 * dir. Reads/writes are cheap (a few bytes); [clear] is what **Forget** calls to drop the record.
 */
class RememberedDeviceStore(private val file: File) {
    fun load(): RememberedDevice? =
        runCatching { if (file.exists()) decodeRememberedDevice(file.readText()) else null }.getOrNull()

    @Synchronized
    fun save(device: RememberedDevice) {
        file.parentFile?.mkdirs()
        file.writeText(encodeRememberedDevice(device))
    }

    @Synchronized
    fun clear() {
        runCatching { file.delete() }
    }

    companion object {
        fun forApp(context: Context): RememberedDeviceStore =
            RememberedDeviceStore(File(context.applicationContext.filesDir, "remembered_device"))
    }
}
