package app.compote.pairing

import android.content.Context
import app.compote.session.ConnectionState
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/**
 * A remembered (paired) peer, persisted so a relaunch can show the device immediately — its friendly
 * [displayName] — and auto-reconnect to it BEFORE any discovery/dial completes. [deviceId] is the
 * stable pin key (never shown); [lastSeenEpochMs] is a best-effort "last connected" timestamp. This
 * is a convenience mirror of the trust store's pin: the pin is the source of truth for *trust*; this
 * record just remembers the human-facing identity + last-seen so the known-device screen is instant.
 *
 * [host]/[port] are the peer's LAST-KNOWN reachable address (task §1): recorded on every successful
 * connect so a relaunch can DIRECT-DIAL the Mac even on a network that blocks mDNS multicast (common
 * on 6GHz/WPA3), where discovery resolves nothing. They are a WHERE hint only — trust is still
 * enforced by the pinned mTLS handshake — and default empty/0 for a record that predates this field.
 */
data class RememberedDevice(
    val deviceId: String,
    val displayName: String,
    val lastSeenEpochMs: Long,
    val host: String = "",
    val port: Int = 0,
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

private fun sanitizeField(s: String): String =
    s.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ')

/**
 * Encodes a [RememberedDevice] to a single TSV line: `lastSeen \t deviceId \t displayName \t host \t
 * port`. The [host]/[port] fields are appended ADDITIVELY (task §1) so a reader that only understands
 * the old three-field line ignores nothing that matters, and an old three-field line decodes here
 * with an empty address. The [deviceId] is guaranteed free of control chars (the trust store enforces
 * it); [displayName] and [host] are sanitized (tab/newline → space) so the one-line format stays
 * unambiguous (a human label / numeric IP never legitimately contains them).
 */
internal fun encodeRememberedDevice(d: RememberedDevice): String {
    val name = sanitizeField(d.displayName)
    val host = sanitizeField(d.host)
    return "${d.lastSeenEpochMs}\t${d.deviceId}\t$name\t$host\t${d.port}"
}

/**
 * Parses a line written by [encodeRememberedDevice]; null for absent / blank / malformed input. The
 * host/port tail is OPTIONAL (task §1): an OLD line without it decodes with an empty address (host
 * "", port 0) instead of crashing, so an in-place upgrade never strands a paired user. Because
 * [displayName] and [host] are sanitized of tabs on write, a full tab-split is unambiguous.
 */
internal fun decodeRememberedDevice(line: String?): RememberedDevice? {
    val s = line?.trim().orEmpty()
    if (s.isEmpty()) return null
    val parts = s.split('\t')
    if (parts.size < 3) return null
    val ts = parts[0].toLongOrNull() ?: return null
    val id = parts[1]
    if (id.isEmpty()) return null
    val host = parts.getOrNull(3)?.trim().orEmpty()
    val port = parts.getOrNull(4)?.trim()?.toIntOrNull() ?: 0
    return RememberedDevice(deviceId = id, displayName = parts[2], lastSeenEpochMs = ts, host = host, port = port)
}

/**
 * The [RememberedDevice] to persist after a live connect to [host]:[port] (task §2): updates the
 * reachable address + last-seen so the NEXT launch can direct-dial it without waiting on mDNS. A
 * blank [host] or a connect to a DIFFERENT [deviceId] preserves the prior address rather than wiping
 * it (e.g. a USB-tether adopt, whose tether IP must not clobber the Wi-Fi address). Pure/Android-free
 * so the self-healing "IP changed → stored address updated" behaviour is unit-testable off-device.
 */
internal fun rememberedAfterConnect(
    prior: RememberedDevice?,
    deviceId: String,
    name: String,
    host: String?,
    port: Int,
    nowMs: Long,
): RememberedDevice {
    val same = prior?.takeIf { it.deviceId == deviceId }
    val addr = host?.takeIf { it.isNotBlank() }?.takeIf { port > 0 }
    return RememberedDevice(
        deviceId = deviceId,
        displayName = name,
        lastSeenEpochMs = nowMs,
        host = addr ?: same?.host.orEmpty(),
        port = if (addr != null) port else same?.port ?: 0,
    )
}

/**
 * Outcome of the direct-dial-first reconnect strategy ([resolveReconnect]). [Adopted] carries the
 * live session token S plus the (host,port) it actually connected to — which the caller persists so
 * the stored address self-heals after an IP change. [Offline] = neither the stored address nor
 * discovery produced a pinned session; stay paired-offline.
 */
sealed interface ReconnectResult<out S> {
    data class Adopted<S>(val session: S, val host: String, val port: Int) : ReconnectResult<S>
    data object Offline : ReconnectResult<Nothing>
}

/**
 * Pure reconnect orchestration (task §3): try the stored last-known address FIRST (direct dial, no
 * mDNS), and ONLY if that yields nothing fall back to discovery (which also picks up an IP change).
 * [directDial]/[discoveredDial] return a live pinned session token or null (they are pinned-only —
 * a `.ready`/TRUSTED handshake or nothing; an unknown/changed identity yields null, never a re-pair);
 * [discover] resolves the peer's CURRENT (host,port) via mDNS or null. Kept Android-free so the
 * "mDNS-blocked network still reconnects" and "IP-changed self-heal" paths are unit-testable.
 */
internal fun <S> resolveReconnect(
    remembered: RememberedDevice,
    directDial: (host: String, port: Int, deviceId: String) -> S?,
    discover: (deviceId: String) -> Pair<String, Int>?,
    discoveredDial: (host: String, port: Int, deviceId: String) -> S?,
): ReconnectResult<S> {
    if (remembered.host.isNotEmpty() && remembered.port > 0) {
        directDial(remembered.host, remembered.port, remembered.deviceId)?.let {
            return ReconnectResult.Adopted(it, remembered.host, remembered.port)
        }
    }
    val (host, port) = discover(remembered.deviceId) ?: return ReconnectResult.Offline
    val session = discoveredDial(host, port, remembered.deviceId) ?: return ReconnectResult.Offline
    return ReconnectResult.Adopted(session, host, port)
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
        // Replace the file in one step: a crash mid-write would forget the Mac.
        val tmp = File(file.path + ".tmp")
        tmp.writeText(encodeRememberedDevice(device))
        Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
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
