package app.compote.transport

data class DiscoveredPeer(val deviceId: String, val host: String, val port: Int)

/** Transport-agnostic discovery. Production impls: mDNS/NsdManager (Android), Bonjour (macOS). */
interface Discovery {
    fun browse(onPeer: (DiscoveredPeer) -> Unit): AutoCloseable
}
