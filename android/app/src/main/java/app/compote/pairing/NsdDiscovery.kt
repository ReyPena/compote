package app.compote.pairing

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.util.Log
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

private const val TAG = "NsdDiscovery"

/**
 * A resolved `_compote._tcp` peer. [name] is the Mac's friendly, human-readable label (Bonjour TXT
 * `n`, e.g. "Rey's MacBook Pro"); [deviceId] is the stable GUID pin key (TXT `did`, falling back to
 * the service instance name); [host] is the NsdManager-resolved numeric IP and [port] the dial port.
 * We surface [name] — never the raw [deviceId] GUID — in the D1 list.
 */
data class ResolvedPeer(val name: String, val deviceId: String, val host: String, val port: Int)

/**
 * Friendly display name from a resolved service's TXT attributes: the Bonjour `n` record (the Mac's
 * computer name). Falls back to a plain, human-friendly [fallback] ("Mac") — NEVER the raw deviceId
 * GUID — when `n` is absent or blank. Pure/Android-free so the choice is unit-testable.
 */
internal fun peerDisplayName(attributes: Map<String, ByteArray?>, fallback: String = "Mac"): String {
    val n = attributes["n"]?.toString(Charsets.UTF_8)?.trim().orEmpty()
    return n.ifEmpty { fallback }
}

/**
 * Stable pin key from a resolved service: the TXT `did` GUID, falling back to the mDNS service
 * instance name when absent. This stays INTERNAL (never shown to the user). Pure/Android-free.
 */
internal fun peerDeviceId(attributes: Map<String, ByteArray?>, serviceName: String): String {
    val did = attributes["did"]?.toString(Charsets.UTF_8)?.trim().orEmpty()
    return did.ifEmpty { serviceName }
}

/**
 * True iff [host] is a numeric IP literal (IPv4 dotted-quad or IPv6, incl. an optional zone id) and
 * therefore dialable WITHOUT a name lookup. Pure and DNS-free (never touches the network), so a
 * `.local` mDNS hostname returns false and gets resolved to an IP before we dial (a raw socket
 * `connect()` to `.local` is unreliable on Android and manifests as a hang → "code expired").
 */
internal fun isNumericIp(host: String): Boolean {
    if (host.isEmpty()) return false
    if (host.contains(':')) {
        // Strip any IPv6 zone id (e.g. "fe80::1%en0") — the interface name is free-form text.
        val addr = host.substringBefore('%')
        return addr.isNotEmpty() && addr.all { it in "0123456789abcdefABCDEF:." }
    }
    val parts = host.split('.')
    if (parts.size != 4) return false
    return parts.all { p -> p.isNotEmpty() && p.all(Char::isDigit) && (p.toIntOrNull() ?: -1) in 0..255 }
}

/**
 * Real LAN discovery over `NsdManager` (Android's mDNS/DNS-SD). Browses `_compote._tcp`, resolves
 * each found service to a `host:port`, and reports the live set of [ResolvedPeer]s to [start]'s
 * callback (which may fire on a binder thread — the caller must hop to the main thread). A
 * [WifiManager.MulticastLock] is held for the lifetime of the browse (Wi-Fi drops multicast without
 * it, so mDNS would silently see nothing) and released on [stop].
 *
 * Lifecycle discipline (no leaks): exactly one [NsdManager.DiscoveryListener] is registered per
 * [start] and unregistered on [stop]; resolves are serialized through a single-flight queue (the
 * legacy `resolveService` API rejects concurrent resolves); [stop] is idempotent and releases the
 * lock, stops discovery, and drops all listeners/state. NsdManager finds nothing on an emulator
 * (multicast doesn't traverse the NAT) — this is exercised on real hardware.
 */
class NsdDiscovery(context: Context) {
    private companion object {
        const val SERVICE_TYPE = "_compote._tcp."
    }

    private val appContext = context.applicationContext
    private val nsd = appContext.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifi = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager

    private val started = AtomicBoolean(false)
    private var multicastLock: WifiManager.MulticastLock? = null
    private var discoveryListener: NsdManager.DiscoveryListener? = null

    private val resolved = ConcurrentHashMap<String, ResolvedPeer>() // serviceName -> peer
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    private var onChange: ((List<ResolvedPeer>) -> Unit)? = null

    /** Begins browsing. Idempotent-guarded: a second [start] without [stop] is a no-op. */
    fun start(onChange: (List<ResolvedPeer>) -> Unit) {
        if (!started.compareAndSet(false, true)) return
        this.onChange = onChange
        acquireMulticastLock()
        val listener = object : NsdManager.DiscoveryListener {
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                Log.w(TAG, "start discovery failed: $errorCode")
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                Log.w(TAG, "stop discovery failed: $errorCode")
            }
            override fun onDiscoveryStarted(serviceType: String) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onServiceFound(service: NsdServiceInfo) {
                if (service.serviceType.trimEnd('.') == SERVICE_TYPE.trimEnd('.')) enqueueResolve(service)
            }
            override fun onServiceLost(service: NsdServiceInfo) {
                if (resolved.remove(service.serviceName) != null) emit()
            }
        }
        discoveryListener = listener
        runCatching { nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener) }
            .onFailure { Log.w(TAG, "discoverServices threw", it); stop() }
    }

    @Synchronized
    private fun enqueueResolve(service: NsdServiceInfo) {
        resolveQueue.addLast(service)
        pumpResolve()
    }

    @Synchronized
    private fun pumpResolve() {
        if (resolving) return
        val next = resolveQueue.removeFirstOrNull() ?: return
        resolving = true
        val listener = object : NsdManager.ResolveListener {
            override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "resolve failed for ${serviceInfo.serviceName}: $errorCode")
                finishResolve()
            }
            override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
                val host = serviceInfo.host?.hostAddress
                if (host != null && serviceInfo.port > 0) {
                    val attrs: Map<String, ByteArray?> = serviceInfo.attributes
                    resolved[serviceInfo.serviceName] = ResolvedPeer(
                        name = peerDisplayName(attrs),
                        deviceId = peerDeviceId(attrs, serviceInfo.serviceName),
                        host = host, // NsdManager-resolved numeric IP — never a `.local` host string
                        port = serviceInfo.port,
                    )
                    emit()
                }
                finishResolve()
            }
        }
        runCatching { nsd.resolveService(next, listener) }
            .onFailure { Log.w(TAG, "resolveService threw", it); finishResolve() }
    }

    @Synchronized
    private fun finishResolve() {
        resolving = false
        pumpResolve()
    }

    private fun emit() {
        if (started.get()) onChange?.invoke(resolved.values.sortedBy { it.name })
    }

    private fun acquireMulticastLock() {
        multicastLock = wifi?.createMulticastLock("compote-nsd")?.apply {
            setReferenceCounted(false)
            runCatching { acquire() }
        }
    }

    /** Idempotent teardown: stop discovery, drop the listener, release the multicast lock, clear state. */
    fun stop() {
        if (!started.compareAndSet(true, false)) return
        discoveryListener?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discoveryListener = null
        onChange = null
        synchronized(this) { resolveQueue.clear(); resolving = false }
        resolved.clear()
        multicastLock?.let { runCatching { if (it.isHeld) it.release() } }
        multicastLock = null
    }
}
