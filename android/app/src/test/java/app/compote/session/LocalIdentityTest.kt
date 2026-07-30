package app.compote.session

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Handshake
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

/**
 * The outgoing [Identity] must carry the static device metadata (name / maker / model) and advertise
 * the battery capability, and that metadata must survive the post-TLS [Handshake] exchange — this is
 * the "identity actually flows" proof requested by the task (over piped streams, no socket needed).
 */
class LocalIdentityTest {
    private val meta = DeviceMetadata(displayName = "Rey's Pixel 8", manufacturer = "Google", model = "Pixel 8")

    @Test
    fun buildLocalIdentityPopulatesMetadataAndBatteryCapability() {
        val id = buildLocalIdentity("phone-abc", meta)
        assertEquals("phone-abc", id.deviceId)
        assertEquals("Rey's Pixel 8", id.displayName)
        assertEquals("Google", id.manufacturer)
        assertEquals("Pixel 8", id.model)
        assertEquals(DeviceType.DEVICE_TYPE_PHONE, id.deviceType)
        assertTrue("must advertise battery OUTGOING", id.outgoingCapabilitiesList.contains(Capabilities.BATTERY))
        assertTrue("must keep the pairing capability", id.outgoingCapabilitiesList.contains(Capabilities.PAIRING))
    }

    @Test
    fun metadataAndBatteryCapabilitySurviveHandshakeExchange() {
        val phone = buildLocalIdentity("phone-abc", meta)
        // A Mac that RECEIVES battery, so negotiation yields "battery" usable in the send direction.
        val mac = Identity.newBuilder()
            .setDeviceId("mac-1")
            .setDisplayName("Rey's MacBook")
            .setDeviceType(DeviceType.DEVICE_TYPE_DESKTOP)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf(Capabilities.PAIRING, Capabilities.BATTERY))
            .addAllOutgoingCapabilities(listOf(Capabilities.PAIRING))
            .build()

        // Cross-wired pipes: phone.out -> mac.in, mac.out -> phone.in.
        val phoneToMac = PipedOutputStream()
        val macIn = PipedInputStream(phoneToMac)
        val macToPhone = PipedOutputStream()
        val phoneIn = PipedInputStream(macToPhone)

        val seen = AtomicReference<Identity?>(null)
        val macThread = thread { seen.set(Handshake.exchange(macIn, macToPhone, mac)) }
        val seenByPhone = Handshake.exchange(phoneIn, phoneToMac, phone)
        macThread.join(5_000)

        val seenByMac = seen.get()!!
        assertEquals("Google", seenByMac.manufacturer)
        assertEquals("Pixel 8", seenByMac.model)
        assertEquals("Rey's Pixel 8", seenByMac.displayName)
        assertTrue("battery must negotiate as usable", Handshake.negotiate(phone, seenByPhone).contains(Capabilities.BATTERY))
    }
}
