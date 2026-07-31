package app.compote.settings

import app.compote.session.CapabilityRecovery
import app.compote.session.CapabilityStatus
import app.compote.session.ToggleableCapability
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Locks the Features & Permissions rationale copy (task §5 / design A6): every capability row states
 * WHY it needs the permission in one plain line so granting feels safe. Guards against a future edit
 * silently dropping a row's rationale back to a bare "Share X with your Mac".
 */
class FeaturesCopyTest {

    @Test fun `every capability has a non-blank title and a rationale subtitle`() {
        ToggleableCapability.entries.forEach { cap ->
            val meta = capabilityMeta(cap)
            assertTrue("$cap title blank", meta.title.isNotBlank())
            assertTrue(
                "$cap subtitle too terse to be a rationale: '${meta.subtitle}'",
                meta.subtitle.length >= 20,
            )
        }
    }

    @Test fun `each rationale names what it accesses`() {
        fun sub(cap: ToggleableCapability) = capabilityMeta(cap).subtitle.lowercase()
        assertTrue(sub(ToggleableCapability.NOTIFICATIONS).contains("notification"))
        assertTrue(sub(ToggleableCapability.MESSAGES).contains("sms"))
        assertTrue(sub(ToggleableCapability.CONTACTS).contains("contact"))
        assertTrue(sub(ToggleableCapability.FILES).contains("file"))
        assertTrue(sub(ToggleableCapability.PHOTOS).contains("photo"))
        assertTrue(sub(ToggleableCapability.CLIPBOARD).contains("clipboard"))
    }

    /**
     * Task §3 — a denied/revoked row surfaces an honest recovery button + note; healthy rows don't.
     * Guards against a future edit dropping the recovery affordance back to a silently-stuck toggle.
     */
    @Test fun `denied and revoked rows carry a recovery label and honest note`() {
        assertNotNull(recoveryLabel(CapabilityRecovery.GRANT))
        assertNotNull(recoveryLabel(CapabilityRecovery.OPEN_SETTINGS))
        assertNull(recoveryLabel(CapabilityRecovery.NONE))

        val needs = recoveryNote(CapabilityStatus.NEEDS_PERMISSION)
        val revoked = recoveryNote(CapabilityStatus.REVOKED)
        assertNotNull(needs)
        assertNotNull(revoked)
        assertTrue("needs-permission note must be honest about the missing grant", needs!!.length >= 20)
        assertTrue("revoked note must explain it stopped working", revoked!!.lowercase().contains("settings"))
        assertNull("a healthy On row has no recovery note", recoveryNote(CapabilityStatus.ON))
        assertNull("an Off row has no recovery note", recoveryNote(CapabilityStatus.OFF))
    }
}
