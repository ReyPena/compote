package app.compote.pairing

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The A8 hub's chip classifiers ([notificationStatus] / [batteryOptStatus]) are pure and Android-free
 * so the NOT_YET vs REVOKED distinction — the crux of "reflects revocations on resume" — is verified
 * without a device.
 */
class PermissionStatusTest {
    @Test fun notificationsEnabledIsGranted() {
        assertEquals(PermStatus.GRANTED, notificationStatus(enabled = true, wasEverGranted = false))
        assertEquals(PermStatus.GRANTED, notificationStatus(enabled = true, wasEverGranted = true))
    }

    /** Never granted, currently off → the grant-at-first-use "Not yet" state. */
    @Test fun neverGrantedIsNotYet() =
        assertEquals(PermStatus.NOT_YET, notificationStatus(enabled = false, wasEverGranted = false))

    /** Was granted, now off (revoked in system settings) → surfaced as REVOKED on resume. */
    @Test fun grantedThenOffIsRevoked() =
        assertEquals(PermStatus.REVOKED, notificationStatus(enabled = false, wasEverGranted = true))

    @Test fun batteryExemptIsGranted() =
        assertEquals(PermStatus.GRANTED, batteryOptStatus(ignoringOptimizations = true))

    @Test fun batteryNotExemptIsOptional() =
        assertEquals(PermStatus.OPTIONAL, batteryOptStatus(ignoringOptimizations = false))
}
