package app.compote.transport

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import kotlin.concurrent.thread

/** UDP-broadcast discovery beacon. Loopback-testable; a fallback to mDNS in production. */
class UdpBeacon(private val udpPort: Int) : Discovery {
    private companion object { const val PREFIX = "compote:v1:" }

    fun advertise(deviceId: String, tcpPort: Int): AutoCloseable {
        val socket = DatagramSocket().apply { broadcast = true }
        val payload = "$PREFIX$deviceId:$tcpPort".toByteArray()
        val running = java.util.concurrent.atomic.AtomicBoolean(true)
        val t = thread(isDaemon = true) {
            val addr = InetAddress.getByName("255.255.255.255")
            val loop = InetAddress.getByName("127.0.0.1")
            while (running.get()) {
                runCatching { socket.send(DatagramPacket(payload, payload.size, addr, udpPort)) }
                // loopback copy so tests (and same-host peers) see it without a broadcast-capable NIC
                runCatching { socket.send(DatagramPacket(payload, payload.size, loop, udpPort)) }
                try {
                    Thread.sleep(500)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    return@thread
                }
            }
        }
        return AutoCloseable { running.set(false); t.interrupt(); socket.close() }
    }

    override fun browse(onPeer: (DiscoveredPeer) -> Unit): AutoCloseable {
        val socket = DatagramSocket(null).apply {
            reuseAddress = true
            bind(java.net.InetSocketAddress(udpPort))
        }
        val running = java.util.concurrent.atomic.AtomicBoolean(true)
        val t = thread(isDaemon = true) {
            val buf = ByteArray(256)
            while (running.get()) {
                val pkt = DatagramPacket(buf, buf.size)
                val ok = runCatching { socket.receive(pkt) }.isSuccess
                if (!ok) continue
                val text = String(pkt.data, 0, pkt.length)
                if (!text.startsWith(PREFIX)) continue
                val rest = text.removePrefix(PREFIX)
                val idx = rest.lastIndexOf(':')
                if (idx <= 0) continue
                val deviceId = rest.substring(0, idx)
                val port = rest.substring(idx + 1).toIntOrNull() ?: continue
                onPeer(DiscoveredPeer(deviceId, pkt.address.hostAddress, port))
            }
        }
        return AutoCloseable { running.set(false); socket.close() }
    }
}
