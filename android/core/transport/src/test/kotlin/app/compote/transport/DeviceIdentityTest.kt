package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import java.security.interfaces.ECPublicKey
import java.time.Instant

class DeviceIdentityTest {
    @Test
    fun generatesSelfSignedCertBoundToDeviceId() {
        val id = DeviceIdentity.generate(deviceId = "dev-123")
        // deviceId is carried and stable
        assertEquals("dev-123", id.deviceId)
        // subject CN contains the deviceId
        assertTrue(id.certificate.subjectX500Principal.name.contains("dev-123"))
        // self-signed: verifies under its own public key, and issuer == subject
        id.certificate.verify(id.keyPair.public)
        assertEquals(id.certificate.subjectX500Principal, id.certificate.issuerX500Principal)
        // currently valid
        id.certificate.checkValidity()
    }

    @Test
    fun distinctGenerationsHaveDistinctDeviceIds() {
        val a = DeviceIdentity.generate()
        val b = DeviceIdentity.generate()
        assertTrue(a.deviceId != b.deviceId)
    }

    @Test
    fun generatedKeyIsOnP256Curve() {
        val id = DeviceIdentity.generate()
        val publicKey = id.keyPair.public as ECPublicKey
        assertEquals(256, publicKey.params.curve.field.fieldSize)
    }
}
