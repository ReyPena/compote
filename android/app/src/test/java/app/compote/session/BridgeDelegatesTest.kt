package app.compote.session

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import app.compote.protocol.gen.Envelope
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * Robolectric coverage of the thin bridge singletons (Contacts/Photo/File) that delegate to their
 * (already-unit-tested) controllers: init idempotency, capability + session wiring, an inbound frame
 * being handed to the controller, and reset. The controllers ignore an unrecognized envelope, so these
 * drive the bridge's own delegation lines without asserting controller internals.
 */
@RunWith(RobolectricTestRunner::class)
class BridgeDelegatesTest {
    private val ctx: Context = ApplicationProvider.getApplicationContext()
    private val env = Envelope.getDefaultInstance()

    @Before
    fun setUp() {
        ContactsBridge.reset(); PhotoBridge.reset(); FileTransferBridge.reset()
    }

    @After
    fun tearDown() {
        ContactsBridge.reset(); PhotoBridge.reset(); FileTransferBridge.reset()
    }

    @Test
    fun contactsBridgeInitIsIdempotentAndDelegates() {
        ContactsBridge.init(ctx)
        ContactsBridge.init(ctx) // second call is a no-op (controller already built)
        ContactsBridge.setCapabilityEnabled(true)
        ContactsBridge.setSession { }
        ContactsBridge.onInboundFrame(env) // handed to the controller; no throw
        ContactsBridge.setSession(null)
    }

    @Test
    fun photoBridgeInitAndDelegates() {
        PhotoBridge.init(ctx)
        PhotoBridge.init(ctx)
        PhotoBridge.setCapabilityEnabled(false)
        PhotoBridge.setSession { }
        PhotoBridge.onInboundFrame(env)
        PhotoBridge.setSession(null)
    }

    @Test
    fun fileTransferBridgeInitDelegatesAndListens() {
        FileTransferBridge.init(ctx)
        FileTransferBridge.init(ctx)
        val snapshots = ArrayList<List<FileTransferInfo>>()
        FileTransferBridge.setListener { snapshots.add(it) }
        // setListener replays the latest snapshot immediately.
        assertTrue(snapshots.isNotEmpty())
        FileTransferBridge.setCapabilityEnabled(false)
        assertFalse(FileTransferBridge.isActive) // no session yet
        FileTransferBridge.setSession { }
        FileTransferBridge.onInboundFrame(env)
        FileTransferBridge.clearTerminal()
        FileTransferBridge.purgePartials() // no-op-safe off a real staging dir
        FileTransferBridge.setSession(null)
        FileTransferBridge.setListener(null)
    }
}
