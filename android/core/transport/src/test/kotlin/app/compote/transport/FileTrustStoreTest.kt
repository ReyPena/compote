package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.junit.jupiter.api.Assertions.assertDoesNotThrow
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertThrows
import java.io.File
import java.io.IOException
import java.nio.file.Files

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

    /**
     * P2-11: the `.der` pin is written atomically (temp file + rename). A crash mid-write leaves a
     * stray partial temp file behind but NEVER a half-written `.der`, so the prior pin survives a
     * reload — it does not get corrupted into a forced re-pair.
     */
    @Test
    fun partialPinWriteLeavesPriorPinIntact(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "peer")
        FileTrustStore(dir).pin("peer", peer.certificate)
        val der = dir.listFiles { f -> f.name.endsWith(".der") }!!.single()

        // Simulate a crash mid-write of a re-pin: a partially-written temp exists, but the atomic
        // rename never completed, so the live .der is untouched.
        File(der.parentFile, "${der.name}.tmp").writeBytes(byteArrayOf(1, 2, 3, 4, 5))

        val reloaded = FileTrustStore(dir)
        assertEquals(Trust.TRUSTED, reloaded.evaluate("peer", peer.certificate))
    }

    @Test
    fun successfulPinLeavesNoStrayTempFile(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "peer")
        FileTrustStore(dir).pin("peer", peer.certificate)
        val tmps = dir.listFiles { f -> f.name.endsWith(".tmp") } ?: emptyArray()
        assertEquals(0, tmps.size)
    }

    /** A crash while the index is rewritten must not lose the other pins, so it is replaced, not edited. */
    @Test
    fun indexIsReplacedAtomicallyNotRewrittenInPlace(@TempDir dir: File, @TempDir outside: File) {
        val first = DeviceIdentity.generate(deviceId = "first")
        val store = FileTrustStore(dir)
        store.pin("first", first.certificate)
        // A hard link keeps seeing the old inode: an in-place rewrite would change it too.
        val before = File(dir, "index.tsv").readText()
        val link = Files.createLink(File(outside, "index").toPath(), File(dir, "index.tsv").toPath())

        store.pin("second", DeviceIdentity.generate(deviceId = "second").certificate)

        assertEquals(before, link.toFile().readText())
        assertEquals(Trust.TRUSTED, FileTrustStore(dir).evaluate("first", first.certificate))
    }

    /** A pin that never reached the disk must not look like a successful pairing. */
    @Test
    fun pinThatCannotBeSavedThrowsAndIsNotTrusted(@TempDir dir: File) {
        val peer = DeviceIdentity.generate(deviceId = "peer")
        val store = FileTrustStore(dir)
        File(dir, "index.tsv").delete()
        File(dir, "index.tsv/blocker").mkdirs() // a non-empty directory cannot be replaced by a file

        assertThrows(IOException::class.java) { store.pin("peer", peer.certificate) }
        assertEquals(Trust.UNKNOWN, store.evaluate("peer", peer.certificate))
    }
}
