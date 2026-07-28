package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull

class TrustStoreTest {
    private val a = DeviceIdentity.generate(deviceId = "peer-A")
    private val aAgain = DeviceIdentity.generate(deviceId = "peer-A") // same id, different cert

    @Test
    fun unknownUntilPinned() {
        val store = InMemoryTrustStore()
        assertEquals(Trust.UNKNOWN, store.evaluate("peer-A", a.certificate))
        assertNull(store.pinned("peer-A"))
    }

    @Test
    fun trustedWhenSameCert() {
        val store = InMemoryTrustStore()
        store.pin("peer-A", a.certificate)
        assertEquals(Trust.TRUSTED, store.evaluate("peer-A", a.certificate))
    }

    @Test
    fun changedWhenDifferentCertForSameId() {
        val store = InMemoryTrustStore()
        store.pin("peer-A", a.certificate)
        assertEquals(Trust.CHANGED, store.evaluate("peer-A", aAgain.certificate))
    }

    @Test
    fun unpinResetsToUnknown() {
        val store = InMemoryTrustStore()
        store.pin("peer-A", a.certificate)
        store.unpin("peer-A")
        assertEquals(Trust.UNKNOWN, store.evaluate("peer-A", a.certificate))
    }
}
