package app.compote.pairing

import app.compote.transport.PairingResult
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The VM's result→screen state mapping ([screenForResult]) is pure and Android-free, so it is
 * unit-tested directly here. Every [PairingResult] must map to a defined screen (the `when` is
 * exhaustive), and the specific failure/recovery screens must be selected for their conditions.
 */
class PairingScreenMappingTest {
    @Test fun pinnedGoesToPaired() =
        assertEquals(PairingScreen.PAIRED, screenForResult(PairingResult.PINNED))

    @Test fun localRejectIsMismatch() =
        assertEquals(PairingScreen.FAILED_MISMATCH, screenForResult(PairingResult.REJECTED_LOCALLY))

    @Test fun peerRejectIsMismatch() =
        assertEquals(PairingScreen.FAILED_MISMATCH, screenForResult(PairingResult.REJECTED_BY_PEER))

    @Test fun fingerprintMismatchIsMismatch() =
        assertEquals(PairingScreen.FAILED_MISMATCH, screenForResult(PairingResult.FINGERPRINT_MISMATCH))

    @Test fun identityChangedIsF3() =
        assertEquals(PairingScreen.FAILED_IDENTITY, screenForResult(PairingResult.IDENTITY_CHANGED))

    @Test fun timeoutIsF1() =
        assertEquals(PairingScreen.FAILED_EXPIRED, screenForResult(PairingResult.TIMEOUT))

    @Test fun protocolErrorsAreGenericFailure() {
        assertEquals(PairingScreen.FAILED, screenForResult(PairingResult.COMMIT_FAILED))
        assertEquals(PairingScreen.FAILED, screenForResult(PairingResult.PROTOCOL_ERROR))
        assertEquals(PairingScreen.FAILED, screenForResult(PairingResult.RATE_LIMITED))
        assertEquals(PairingScreen.FAILED, screenForResult(PairingResult.INVALID_TOKEN))
    }

    /** Guard: identity-changed must have its OWN screen — never the generic failure or mismatch. */
    @Test fun identityChangedIsNeverGenericOrMismatch() {
        val s = screenForResult(PairingResult.IDENTITY_CHANGED)
        assert(s != PairingScreen.FAILED)
        assert(s != PairingScreen.FAILED_MISMATCH)
    }

    // ---- Manual-IP endpoint parsing (the always-available real dial path) ----------------------

    @Test fun manualEndpointParsesHostAndPort() {
        val ep = parseManualEndpoint("192.168.1.42:57123")
        assertEquals("192.168.1.42", ep?.host)
        assertEquals(57123, ep?.port)
    }

    @Test fun manualEndpointParsesIpv6() {
        val ep = parseManualEndpoint("[fe80::1]:5000")
        assertEquals("fe80::1", ep?.host)
        assertEquals(5000, ep?.port)
    }

    @Test fun manualEndpointRejectsMissingOrBadPort() {
        assertEquals(null, parseManualEndpoint("192.168.1.42"))
        assertEquals(null, parseManualEndpoint("192.168.1.42:"))
        assertEquals(null, parseManualEndpoint("192.168.1.42:70000"))
        assertEquals(null, parseManualEndpoint("   "))
    }
}
