package app.compote.pairing

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Direct-dial-first reconnect proof (task §3), pure with FAKES for the dialer + mDNS discovery. Proves
 * the real-device fix: on a network that blocks mDNS multicast (discovery resolves NOTHING) a stored
 * last-known address still reconnects; a stale/unreachable stored IP falls back to discovery and
 * self-heals; and an identity-changed peer is NEVER adopted on either path (pinned-only preserved —
 * a dial that would re-pair is modeled as a `null` return from the pinned-only dialer).
 */
class ReconnectStrategyTest {
    private val remembered = RememberedDevice("mac-1", "Rey's MacBook Pro", 1L, host = "10.0.0.5", port = 5000)

    /** Records every dial the strategy attempts so we can assert WHICH path ran. */
    private class DialLog { val calls = mutableListOf<Triple<String, Int, String>>() }

    @Test
    fun directDialToStoredHostReconnectsWhenDiscoveryResolvesNothing() {
        val direct = DialLog()
        var discoveryConsulted = false
        val result = resolveReconnect<String>(
            remembered,
            directDial = { h, p, id -> direct.calls.add(Triple(h, p, id)); "session@$h" },
            discover = { discoveryConsulted = true; null }, // mDNS blocked → resolves nothing
            discoveredDial = { _, _, _ -> error("must not dial via discovery") },
        )
        assertEquals("must direct-dial the stored address", listOf(Triple("10.0.0.5", 5000, "mac-1")), direct.calls)
        assertFalse("a successful direct dial needs no mDNS", discoveryConsulted)
        assertEquals(ReconnectResult.Adopted("session@10.0.0.5", "10.0.0.5", 5000), result)
    }

    @Test
    fun directDialUnreachableFallsBackToDiscoveryAndSelfHeals() {
        val discovered = DialLog()
        val result = resolveReconnect<String>(
            remembered,
            directDial = { _, _, _ -> null }, // stored IP unreachable (Mac moved networks)
            discover = { "10.0.0.99" to 5000 }, // mDNS finds it at a NEW IP
            discoveredDial = { h, p, id -> discovered.calls.add(Triple(h, p, id)); "session@$h" },
        )
        assertEquals(listOf(Triple("10.0.0.99", 5000, "mac-1")), discovered.calls)
        // Adopted at the NEW address → the caller persists it (self-heal on IP change).
        assertEquals(ReconnectResult.Adopted("session@10.0.0.99", "10.0.0.99", 5000), result)
    }

    @Test
    fun identityChangedOnBothPathsNeverAdopts() {
        // A pinned-only dialer returns null for an unknown/changed cert. Both the direct dial (stale IP
        // now a different Mac) and the discovered dial reject it → stay offline, no adopt, no re-pair.
        val result = resolveReconnect<String>(
            remembered,
            directDial = { _, _, _ -> null },
            discover = { "10.0.0.99" to 5000 },
            discoveredDial = { _, _, _ -> null }, // identity-changed → refused
        )
        assertEquals(ReconnectResult.Offline, result)
    }

    @Test
    fun noStoredAddressGoesStraightToDiscovery() {
        val hostless = remembered.copy(host = "", port = 0)
        val direct = DialLog()
        val result = resolveReconnect<String>(
            hostless,
            directDial = { h, p, id -> direct.calls.add(Triple(h, p, id)); "x" },
            discover = { "10.0.0.7" to 5000 },
            discoveredDial = { h, _, _ -> "session@$h" },
        )
        assertTrue("no stored address → the direct fast path is skipped", direct.calls.isEmpty())
        assertEquals(ReconnectResult.Adopted("session@10.0.0.7", "10.0.0.7", 5000), result)
    }

    @Test
    fun discoveryEmptyAndNoUsableAddressStaysOffline() {
        val result = resolveReconnect<String>(
            remembered,
            directDial = { _, _, _ -> null },
            discover = { null },
            discoveredDial = { _, _, _ -> error("no peer to dial") },
        )
        assertEquals(ReconnectResult.Offline, result)
    }
}
