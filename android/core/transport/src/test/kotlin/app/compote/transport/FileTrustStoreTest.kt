package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.junit.jupiter.api.Assertions.assertEquals
import java.io.File

class FileTrustStoreTest {
    @Test
    fun pinsSurviveReload(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "peer/with:odd*chars")
        FileTrustStore(dir).pin("peer/with:odd*chars", peer.certificate)
        // a fresh instance over the same dir must see the pin
        val reloaded = FileTrustStore(dir)
        assertEquals(Trust.TRUSTED, reloaded.evaluate("peer/with:odd*chars", peer.certificate))
    }

    @Test
    fun unpinRemovesFromDisk(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "p")
        val store = FileTrustStore(dir)
        store.pin("p", peer.certificate)
        store.unpin("p")
        assertEquals(Trust.UNKNOWN, FileTrustStore(dir).evaluate("p", peer.certificate))
    }
}
