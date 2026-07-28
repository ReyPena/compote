package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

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

    @Test
    fun concurrentPinsAreAllPresentUnderLoad() {
        val store = InMemoryTrustStore()
        val n = 100
        val identities = (0 until n).map { DeviceIdentity.generate(deviceId = "peer-$it") }
        val pool = Executors.newFixedThreadPool(16)
        val ready = CountDownLatch(n)
        try {
            identities.forEach { id ->
                pool.submit {
                    store.pin(id.deviceId, id.certificate)
                    ready.countDown()
                }
            }
            assertTrue(ready.await(5, TimeUnit.SECONDS), "all pins should complete within timeout")
            identities.forEach { id ->
                assertEquals(Trust.TRUSTED, store.evaluate(id.deviceId, id.certificate))
            }
        } finally {
            pool.shutdownNow()
        }
    }
}
