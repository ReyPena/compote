package app.compote

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SelfTestTest {
    @Test
    fun selfTestPassesAndReportsAllThreeChecks() {
        val result = SelfTest.run()
        assertTrue("self-test should pass; lines=${result.lines}", result.passed)
        // one line per check
        assertTrue(result.lines.any { it.startsWith("codec round-trip: OK") })
        assertTrue(result.lines.any { it.startsWith("session routing: OK") })
        assertTrue(result.lines.any { it.startsWith("roster state: CONNECTED") })
    }

    @Test
    fun resultIsDeterministic() {
        assertEquals(SelfTest.run().passed, SelfTest.run().passed)
    }
}
