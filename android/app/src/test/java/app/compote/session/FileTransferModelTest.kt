package app.compote.session

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure-function coverage of the file-transfer free-space gates. P2-9: an inbound offer needs room for
 * BOTH the cached `.part` AND the Downloads publish copy (~2x) — they coexist at publish. P2-2: an
 * outbound stage needs room for only the SINGLE staged copy (~1x). Both reject negative/oversize sizes.
 */
class FileTransferModelTest {

    private val size = 100L * 1024 * 1024 // 100 MiB
    private val margin = FILE_FREE_SPACE_MARGIN

    // ---- P2-9: receive requires 2*size + margin (cache + publish copies coexist) ----------------

    @Test
    fun inboundOfferRequiresRoomForBothCacheAndPublishCopies() {
        // Room for one copy + margin was the OLD (buggy) threshold — must now be rejected.
        assertFalse("one-copy headroom is insufficient", fileOfferAcceptable(size, size + margin))
        assertFalse("just under two copies is insufficient", fileOfferAcceptable(size, 2 * size + margin - 1))
        // Room for both copies + margin is accepted.
        assertTrue("two copies + margin is sufficient", fileOfferAcceptable(size, 2 * size + margin))
    }

    @Test
    fun inboundOfferRejectsNegativeAndOversize() {
        assertFalse(fileOfferAcceptable(-1, Long.MAX_VALUE))
        assertFalse(fileOfferAcceptable(FILE_MAX_BYTES + 1, Long.MAX_VALUE))
        assertTrue(fileOfferAcceptable(0, margin))
    }

    // ---- P2-2: outbound stage needs only a single copy + margin ---------------------------------

    @Test
    fun outboundStageRequiresOnlyASingleCopy() {
        assertTrue("one copy + margin is sufficient to stage a send", outboundStageAcceptable(size, size + margin))
        assertFalse("just under one copy + margin is insufficient", outboundStageAcceptable(size, size + margin - 1))
    }

    @Test
    fun outboundStageRejectsNegativeAndOversize() {
        assertFalse(outboundStageAcceptable(-1, Long.MAX_VALUE))
        assertFalse(outboundStageAcceptable(FILE_MAX_BYTES + 1, Long.MAX_VALUE))
    }
}
