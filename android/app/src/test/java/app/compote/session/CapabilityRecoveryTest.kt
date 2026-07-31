package app.compote.session

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Locks the permission-denied / revoked recovery routing on the Features screen (task §3): a
 * capability whose permission was denied or later revoked must offer a clear, honest recovery — never
 * a silently-stuck toggle. NEEDS_PERMISSION re-runs the grant (the runtime ask / listener deep-link);
 * REVOKED — where a re-request is auto-denied — sends the user to the app's system settings. On/Off
 * rows offer nothing. Pure so the routing is unit-testable without a device.
 */
class CapabilityRecoveryTest {
    @Test fun `needs-permission re-runs the grant`() =
        assertEquals(CapabilityRecovery.GRANT, capabilityRecovery(CapabilityStatus.NEEDS_PERMISSION))

    @Test fun `revoked routes to system settings`() =
        assertEquals(CapabilityRecovery.OPEN_SETTINGS, capabilityRecovery(CapabilityStatus.REVOKED))

    @Test fun `on and off rows offer no recovery`() {
        assertEquals(CapabilityRecovery.NONE, capabilityRecovery(CapabilityStatus.ON))
        assertEquals(CapabilityRecovery.NONE, capabilityRecovery(CapabilityStatus.OFF))
    }
}
