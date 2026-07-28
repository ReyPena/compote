package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertDoesNotThrow
import org.junit.jupiter.api.Assertions.assertEquals
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

class UdpBeaconTest {
    @Test
    fun closingAdvertiserDuringSleepDoesNotThrow() {
        val beacon = UdpBeacon(46001)
        val advert = beacon.advertise(deviceId = "dev-close", tcpPort = 51821)
        // close while the beacon thread is very likely mid-sleep(500); must interrupt cleanly.
        assertDoesNotThrow { advert.close() }
    }

    @Test
    fun advertisedBeaconIsDiscovered() {
        val udpPort = 45999
        val beacon = UdpBeacon(udpPort)
        val found = CompletableFuture<DiscoveredPeer>()
        val browser = beacon.browse { peer -> if (!found.isDone) found.complete(peer) }
        val advert = beacon.advertise(deviceId = "dev-xyz", tcpPort = 51820)
        try {
            val peer = found.get(5, TimeUnit.SECONDS)
            assertEquals("dev-xyz", peer.deviceId)
            assertEquals(51820, peer.port)
        } finally {
            advert.close(); browser.close()
        }
    }
}
