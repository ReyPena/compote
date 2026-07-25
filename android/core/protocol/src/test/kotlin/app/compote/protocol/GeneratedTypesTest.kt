package app.compote.protocol

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals

class GeneratedTypesTest {
    @Test
    fun buildsIdentity() {
        val id = Identity.newBuilder()
            .setDeviceId("device-abc")
            .setDisplayName("Phone")
            .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1)
            .build()
        assertEquals("device-abc", id.deviceId)
        assertEquals(DeviceType.DEVICE_TYPE_PHONE, id.deviceType)
    }
}
