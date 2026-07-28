package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.junit.jupiter.api.Assertions.assertDoesNotThrow
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertThrows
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

    @Test
    fun corruptDerFileDoesNotCrashConstructionAndValidPinsStillLoad(@TempDir dir: File) {
        val good = DeviceIdentity.generate(deviceId = "good-peer")
        FileTrustStore(dir).pin("good-peer", good.certificate)

        // inject a garbage .der entry with a matching index.tsv line
        File(dir, "deadbeef.der").writeBytes(byteArrayOf(1, 2, 3, 4, 5))
        File(dir, "index.tsv").appendText("\ndeadbeef\tbroken-peer")

        val reloaded: FileTrustStore = assertDoesNotThrow<FileTrustStore> { FileTrustStore(dir) }
        assertEquals(Trust.TRUSTED, reloaded.evaluate("good-peer", good.certificate))
        assertEquals(Trust.UNKNOWN, reloaded.evaluate("broken-peer", good.certificate))
    }

    @Test
    fun pinRejectsDeviceIdWithControlCharacters(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "bad")
        val store = FileTrustStore(dir)
        assertThrows(IllegalArgumentException::class.java) {
            store.pin("bad\npeer", peer.certificate)
        }
    }
}
