package app.compote

import org.junit.Assert.assertTrue
import org.junit.Test

class TransportSelfTestTest {
    @Test
    fun transportSelfTestPasses() {
        val result = TransportSelfTest.run()
        assertTrue("transport self-test should pass; lines=${result.lines}", result.passed)
    }
}
