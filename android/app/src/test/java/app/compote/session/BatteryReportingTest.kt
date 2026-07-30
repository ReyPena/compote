package app.compote.session

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BatteryReportingTest {
    @Test
    fun batteryEnvelopeCarriesFakeState() {
        val env = batteryEnvelope(BatteryState(level = 73, charging = true, low = false))
        assertTrue(env.hasBattery())
        assertEquals(73, env.battery.level)
        assertTrue(env.battery.charging)
        assertFalse(env.battery.low)
    }

    @Test
    fun batteryLevelIsClampedToWireContract() {
        assertEquals(100, batteryEnvelope(BatteryState(140, charging = false, low = false)).battery.level)
        assertEquals(0, batteryEnvelope(BatteryState(-5, charging = false, low = true)).battery.level)
    }

    @Test
    fun throttleSendsFirstThenGatesUnchangedUntilInterval() {
        val a = BatteryState(50, charging = false, low = false)
        // No prior report -> always send.
        assertTrue(shouldSendBattery(lastSent = null, lastSentAtMs = 0, current = a, nowMs = 0))
        // Unchanged and within the quiet window -> suppress.
        assertFalse(shouldSendBattery(lastSent = a, lastSentAtMs = 1_000, current = a, nowMs = 5_000))
        // Level change -> send immediately.
        assertTrue(shouldSendBattery(a, 1_000, a.copy(level = 49), 5_000))
        // Charging change -> send immediately.
        assertTrue(shouldSendBattery(a, 1_000, a.copy(charging = true), 5_000))
        // Unchanged but past the interval -> heartbeat send.
        assertTrue(shouldSendBattery(a, 1_000, a, 1_000 + BATTERY_MIN_INTERVAL_MS))
    }
}
