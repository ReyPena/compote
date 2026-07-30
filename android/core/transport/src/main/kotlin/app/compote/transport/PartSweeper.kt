package app.compote.transport

import java.nio.file.Files
import java.nio.file.Path

/**
 * SF-1 housekeeping for the file-transfer staging dir. A `.part` staging file (a received partial
 * `<name>.<sha16>.part`, or an outbound `send-*.part` copy) exists only during a live transfer: it is
 * atomic-renamed away on success and deleted on cancel/mismatch. Anything left behind is the carcass
 * of an interrupted transfer — sensitive plaintext at rest with no other GC.
 *
 * [purge] is the single seam called both at launch (an in-flight transfer can never span a process
 * start, so every `.part` present is stale) and on Forget/unpair (resume across a re-pair is
 * impossible, so the bytes are dead weight). Only ever touches the top level of [dir] and only
 * regular `*.part` files — never recurses, never follows into other dirs. Off-main; swallows per-file
 * IO errors so one locked file can't abort the sweep.
 */
public object PartSweeper {
    private const val PART_GLOB = "*.part"

    /**
     * Delete every regular `*.part` file directly inside [dir]. No-op if [dir] is absent or not a
     * directory. Returns the number actually deleted (for tests / callers).
     */
    public fun purge(dir: Path): Int {
        if (!Files.isDirectory(dir)) return 0
        var deleted = 0
        runCatching {
            Files.newDirectoryStream(dir, PART_GLOB).use { stream ->
                for (p in stream) {
                    if (!Files.isRegularFile(p)) continue
                    if (runCatching { Files.deleteIfExists(p) }.getOrDefault(false)) deleted++
                }
            }
        }
        return deleted
    }
}
