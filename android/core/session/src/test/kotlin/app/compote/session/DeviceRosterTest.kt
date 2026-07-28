package app.compote.session

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.assertThrows
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class DeviceRosterTest {
    @Test
    fun upsertThenGet() {
        val roster = DeviceRoster()
        val d = roster.upsert("dev-1", displayName = "Rey's Pixel")
        assertEquals("dev-1", d.deviceId)
        assertEquals("Rey's Pixel", d.displayName)
        assertEquals(ConnectionState.DISCOVERED, d.state)
        assertEquals("Rey's Pixel", roster.get("dev-1")!!.displayName)
        assertNull(roster.get("nope"))
    }

    @Test
    fun updateStateAppliesTheStateMachine() {
        val roster = DeviceRoster()
        roster.upsert("d")
        roster.updateState("d", ConnectionState.PAIRING)
        val connected = roster.updateState("d", ConnectionState.CONNECTED)
        assertEquals(ConnectionState.CONNECTED, connected.state)
        // illegal jump is rejected
        assertThrows<IllegalStateException> { roster.updateState("d", ConnectionState.DISCOVERED) }
    }

    @Test
    fun updateStateOnUnknownDeviceThrows() {
        assertThrows<NoSuchElementException> { DeviceRoster().updateState("ghost", ConnectionState.OFFLINE) }
    }

    @Test
    fun upsertPreservesStateButUpdatesMetadata() {
        val roster = DeviceRoster()
        roster.upsert("d")
        roster.updateState("d", ConnectionState.PAIRING)
        val id = Identity.newBuilder().setDeviceId("d").setDeviceType(DeviceType.DEVICE_TYPE_PHONE).build()
        val updated = roster.upsert("d", displayName = "New Name", identity = id)
        assertEquals(ConnectionState.PAIRING, updated.state) // state preserved
        assertEquals("New Name", updated.displayName)
        assertEquals("d", updated.identity!!.deviceId)
    }

    @Test
    fun concurrentUpsertsAllLand() {
        val roster = DeviceRoster()
        val pool = Executors.newFixedThreadPool(8)
        val latch = CountDownLatch(200)
        repeat(200) { i ->
            pool.execute { roster.upsert("dev-$i"); latch.countDown() }
        }
        latch.await(5, TimeUnit.SECONDS)
        pool.shutdown()
        assertEquals(200, roster.all().size)
    }
}
