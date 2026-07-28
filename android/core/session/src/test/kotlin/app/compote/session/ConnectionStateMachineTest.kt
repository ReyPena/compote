package app.compote.session

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.assertThrows
import app.compote.session.ConnectionState.*

class ConnectionStateMachineTest {
    @Test
    fun allowsTheHappyPathLifecycle() {
        assertTrue(ConnectionStateMachine.canTransition(DISCOVERED, PAIRING))
        assertTrue(ConnectionStateMachine.canTransition(PAIRING, CONNECTED))
        assertTrue(ConnectionStateMachine.canTransition(CONNECTED, DEGRADED))
        assertTrue(ConnectionStateMachine.canTransition(DEGRADED, CONNECTED))
        assertTrue(ConnectionStateMachine.canTransition(CONNECTED, PAIRED_OFFLINE))
        assertTrue(ConnectionStateMachine.canTransition(PAIRED_OFFLINE, CONNECTING))
        assertTrue(ConnectionStateMachine.canTransition(CONNECTING, CONNECTED))
    }

    @Test
    fun rejectsIllegalTransitions() {
        assertFalse(ConnectionStateMachine.canTransition(DISCOVERED, CONNECTED)) // must pair or connect first
        assertFalse(ConnectionStateMachine.canTransition(OFFLINE, DEGRADED))
        assertFalse(ConnectionStateMachine.canTransition(PAIRED_OFFLINE, CONNECTED)) // must go through CONNECTING
    }

    @Test
    fun transitionReturnsTargetOrThrows() {
        assertEquals(CONNECTED, ConnectionStateMachine.transition(CONNECTING, CONNECTED))
        assertThrows<IllegalStateException> { ConnectionStateMachine.transition(OFFLINE, DEGRADED) }
    }
}
