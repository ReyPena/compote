package app.compote.transport

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.nio.file.Files
import java.nio.file.Path

/**
 * SF-1: orphaned `.part` staging files leave sensitive plaintext at rest with no GC and survive
 * Forget. [PartSweeper.purge] is the single seam called both at launch (sweep — no transfer can span
 * a process start) and on Forget/unpair (purge — resume across a re-pair is impossible).
 */
class PartSweeperTest {

    private fun touch(dir: Path, name: String, bytes: ByteArray = byteArrayOf(1, 2, 3)): Path {
        val p = dir.resolve(name)
        Files.write(p, bytes)
        return p
    }

    @Test
    fun `sweep removes a stale received partial`(@TempDir dir: Path) {
        // A received partial left by an interrupted transfer: <name>.<sha16>.part
        val stale = touch(dir, "secret.pdf.0123456789abcdef.part")

        val deleted = PartSweeper.purge(dir)

        assertEquals(1, deleted)
        assertFalse(Files.exists(stale), "stale .part must be swept")
    }

    @Test
    fun `forget purges all partials, both received and outbound staged`(@TempDir dir: Path) {
        val received = touch(dir, "photo.jpg.abcdef0123456789.part")
        val outbound = touch(dir, "send-8471.part") // Files.createTempFile(staging, "send-", ".part")

        val deleted = PartSweeper.purge(dir)

        assertEquals(2, deleted)
        assertFalse(Files.exists(received))
        assertFalse(Files.exists(outbound))
    }

    @Test
    fun `sweep leaves non-part files untouched`(@TempDir dir: Path) {
        val keep = touch(dir, "finished.pdf")
        val part = touch(dir, "x.deadbeefdeadbeef.part")

        PartSweeper.purge(dir)

        assertTrue(Files.exists(keep), "a non-.part file must NOT be deleted")
        assertFalse(Files.exists(part))
    }

    @Test
    fun `sweep does not recurse into subdirectories`(@TempDir dir: Path) {
        val sub = Files.createDirectory(dir.resolve("sub"))
        val nested = touch(sub, "nested.aaaaaaaaaaaaaaaa.part")

        val deleted = PartSweeper.purge(dir)

        assertEquals(0, deleted)
        assertTrue(Files.exists(nested), "sweep must only touch the top-level staging dir")
    }

    @Test
    fun `sweep on a missing directory is a no-op`(@TempDir dir: Path) {
        val missing = dir.resolve("does-not-exist")
        assertEquals(0, PartSweeper.purge(missing))
    }

    @Test
    fun `sweep on an empty directory is a no-op`(@TempDir dir: Path) {
        assertEquals(0, PartSweeper.purge(dir))
    }
}
