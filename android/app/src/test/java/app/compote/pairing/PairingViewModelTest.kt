package app.compote.pairing

import android.app.Application
import android.os.Looper
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import androidx.test.core.app.ApplicationProvider
import app.compote.session.ClipboardBridge
import app.compote.session.ConnectionState
import app.compote.session.ContactsBridge
import app.compote.session.FileTransferBridge
import app.compote.session.NotificationBridge
import app.compote.session.PhotoBridge
import app.compote.session.ToggleableCapability
import app.compote.transport.DeviceIdentity
import app.compote.transport.FileTrustStore
import app.compote.transport.QrToken
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.io.File
import java.time.Duration

/**
 * End-to-end coverage of the pairing state machine ([PairingViewModel]) under Robolectric, driving the
 * REAL in-process TLS loopback ([LoopbackPairing]) and a multi-accept [TestMacResponder] over real
 * sockets. Every terminal screen is reached through the production code path (no state is faked): the
 * happy SAS + QR pins, every failure rung (reject / timeout / no-peer / identity-changed / mismatch),
 * disconnect / forget / reconnect, and the capability/permission surface.
 *
 * The io work runs on the VM's real background executor and posts back to the paused Robolectric main
 * looper; [await] idles that looper until the observable state settles, and [advance] fast-forwards the
 * scheduled watchdogs so the timeout rungs don't wait wall-clock seconds.
 */
@RunWith(RobolectricTestRunner::class)
class PairingViewModelTest {
    private fun app(): Application = ApplicationProvider.getApplicationContext()

    private fun idle() = shadowOf(Looper.getMainLooper()).idle()
    private fun advance(ms: Long) = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(ms))

    private fun await(timeoutMs: Long = 15_000, cond: () -> Boolean) {
        val end = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < end) {
            idle()
            if (cond()) return
            Thread.sleep(10)
        }
        idle()
    }

    private fun newVm(): PairingViewModel = PairingViewModel(app()).also {
        it.seedIdentityForTest(DeviceIdentity.generate(deviceId = "test-phone"))
        idle()
    }

    @Before
    fun resetBridges() {
        NotificationBridge.reset()
        ClipboardBridge.reset()
        FileTransferBridge.reset()
        ContactsBridge.reset()
        PhotoBridge.reset()
    }

    @After
    fun tearDownBridges() = resetBridges()

    // ---- Launch / navigation (happy) ----------------------------------------------------------

    @Test
    fun freshLaunchLandsOnWelcome() {
        assertEquals(PairingScreen.WELCOME, newVm().screen)
    }

    @Test
    fun initDiskAndIpcLoadRunsOffTheCallingThread() {
        // P2-5: the constructor must not read SharedPreferences / the grants IPC / the roster / the
        // pins on the calling thread. The load records which thread it ran on; it must be the io
        // executor, never the constructing (test/main) thread.
        val callingThread = Thread.currentThread().name
        val vm = PairingViewModel(app()).also { it.seedIdentityForTest(DeviceIdentity.generate(deviceId = "t")) }
        await { vm.initLoadThreadName != null }
        assertEquals("pairing-io", vm.initLoadThreadName)
        assertFalse("init load must not run on the calling thread", vm.initLoadThreadName == callingThread)
    }

    @Test
    fun scanQrNavigatesThroughCameraPriming() {
        val vm = newVm()
        vm.onScanQr()
        assertEquals(PairingScreen.CAMERA_PRIMING, vm.screen)
        vm.onCameraGranted()
        assertEquals(PairingScreen.QR_SCANNER, vm.screen)
        assertNull(vm.qrError)
    }

    @Test
    fun cameraDeniedFallsThroughToDiscoveryWithNotice() {
        val vm = newVm()
        vm.onScanQr()
        vm.onCameraDenied()
        assertTrue(vm.cameraDeniedNotice)
        await { vm.foundDevices.isNotEmpty() }
        assertEquals(PairingScreen.DISCOVERING, vm.screen)
        vm.onBackToWelcome()
    }

    // ---- SAS via the DEBUG loopback row (cosmetic connect) ------------------------------------

    @Test
    fun loopbackSasHappyPathPinsAndShowsConnectedCosmetically() {
        val vm = newVm()
        vm.onEnterCodeInstead()
        await { vm.foundDevices.isNotEmpty() }
        vm.onDeviceTapped()
        await { vm.screen == PairingScreen.SAS_CONFIRM }
        assertNotNull(vm.sasCode)
        vm.onConfirm()
        await { vm.screen == PairingScreen.PAIRED }
        assertEquals(ConnectionState.CONNECTED, vm.connectionState)
        assertNotNull(vm.pairedWith)
        vm.onContinueFromPaired()
        assertEquals(PairingScreen.PERMISSION_HUB, vm.screen)
        vm.noteNotificationsGranted(true)
        assertTrue(vm.notificationsEverGranted)
        vm.onDonePermissionHub()
        assertEquals(PairingScreen.WELCOME, vm.screen)
    }

    @Test
    fun loopbackRejectByPeerLandsOnMismatch() {
        val vm = newVm()
        vm.startScenario(LoopbackOutcome.REJECT)
        await { vm.foundDevices.isNotEmpty() }
        vm.onDeviceTapped()
        await { vm.screen == PairingScreen.SAS_CONFIRM }
        vm.onConfirm()
        await { vm.screen == PairingScreen.FAILED_MISMATCH }
        assertEquals(PairingScreen.FAILED_MISMATCH, vm.screen)
        vm.onRetryFromFailed()
        assertEquals(PairingScreen.WELCOME, vm.screen)
    }

    @Test
    fun userRejectSendsRejectAndLandsOnMismatch() {
        val vm = newVm()
        vm.startScenario(LoopbackOutcome.PIN)
        await { vm.foundDevices.isNotEmpty() }
        vm.onDeviceTapped()
        await { vm.screen == PairingScreen.SAS_CONFIRM }
        vm.onReject()
        idle()
        assertEquals(PairingScreen.FAILED_MISMATCH, vm.screen)
        assertNull(vm.sasCode)
    }

    @Test
    fun identityChangedRoutesToF3ThenForgetAndPairAgainRepins() {
        val vm = newVm()
        vm.startScenario(LoopbackOutcome.IDENTITY_CHANGED)
        await { vm.foundDevices.isNotEmpty() }
        vm.onDeviceTapped()
        await { vm.screen == PairingScreen.FAILED_IDENTITY }
        assertNotNull(vm.identityChangedName)
        // F3 recovery: unpin + re-run discovery against the same (now-unpinned) scenario store.
        vm.onForgetAndPairAgain()
        await { vm.foundDevices.isNotEmpty() }
        assertEquals(PairingScreen.DISCOVERING, vm.screen)
        assertNull(vm.identityChangedName)
        vm.onBackToWelcome()
    }

    @Test
    fun timeoutScenarioFiresWatchdogToExpired() {
        val vm = newVm()
        vm.startScenario(LoopbackOutcome.TIMEOUT)
        await { vm.foundDevices.isNotEmpty() }
        vm.onDeviceTapped()
        // The responder parks; the pairing watchdog (3s injected) must surface F1.
        advance(3_100)
        await { vm.screen == PairingScreen.FAILED_EXPIRED }
        assertEquals(PairingScreen.FAILED_EXPIRED, vm.screen)
        vm.onBackToWelcome()
    }

    @Test
    fun noPeerSurfaceTroubleshooterAfterDiscoveryWatchdog() {
        val vm = newVm()
        vm.startScenario(LoopbackOutcome.NO_PEER)
        assertEquals(PairingScreen.DISCOVERING, vm.screen)
        advance(2_100)
        idle()
        assertTrue(vm.showTroubleshooterEntry)
        vm.onOpenTroubleshooter()
        assertEquals(PairingScreen.TROUBLESHOOTER, vm.screen)
        vm.onTroubleshooterRetry()
        await { vm.foundDevices.isNotEmpty() }
        assertEquals(PairingScreen.DISCOVERING, vm.screen)
        vm.onBackToWelcome()
    }

    // ---- QR scenarios (real PeerDial.qr over the loopback) ------------------------------------

    @Test
    fun qrScenarioPinsWithoutDigitCompare() {
        val vm = newVm()
        vm.startQrScenario(mismatch = false)
        await { vm.screen == PairingScreen.PAIRED || vm.screen == PairingScreen.FAILED }
        assertEquals(PairingScreen.PAIRED, vm.screen)
        vm.onBackToWelcome()
    }

    @Test
    fun qrScenarioFingerprintMismatchFailsClosed() {
        val vm = newVm()
        vm.startQrScenario(mismatch = true)
        await { vm.screen == PairingScreen.FAILED_MISMATCH || vm.screen == PairingScreen.FAILED }
        assertEquals(PairingScreen.FAILED_MISMATCH, vm.screen)
        vm.onBackToWelcome()
    }

    @Test
    fun qrDecodeOfGarbageSetsErrorAndStaysPut() {
        val vm = newVm()
        vm.onScanQr()
        vm.onCameraGranted()
        vm.onQrDecoded("http://not-a-compote-code")
        assertNotNull(vm.qrError)
        assertEquals(PairingScreen.QR_SCANNER, vm.screen)
    }

    // ---- REAL SAS dial against a live multi-accept responder ----------------------------------

    @Test
    fun realSasDialBuildsLiveSessionThenDisconnect() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onDeviceTapped(FoundDevice("Mac", "on net", "127.0.0.1", mac.port, mac.deviceId))
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }
            assertEquals(PairingScreen.PAIRED, vm.screen)
            // A live session is adopted → the bridges receive a sender.
            vm.onDisconnect()
            idle()
            assertEquals(ConnectionState.PAIRED_OFFLINE, vm.connectionState)
        } finally {
            mac.close()
        }
    }

    @Test
    fun realSasDialThenForgetReturnsToWelcome() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onDeviceTapped(FoundDevice("Mac", "on net", "127.0.0.1", mac.port, mac.deviceId))
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }
            vm.onForget()
            idle()
            assertEquals(PairingScreen.WELCOME, vm.screen)
        } finally {
            mac.close()
        }
    }

    @Test
    fun realConnectByAddressReconnectAfterDisconnect() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onConnectByAddress("127.0.0.1:${mac.port}")
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }
            vm.onDisconnect()
            idle()
            assertEquals(ConnectionState.PAIRED_OFFLINE, vm.connectionState)
        } finally {
            mac.close()
        }
    }

    @Test
    fun macPairedByAddressIsRememberedReconnectsAndIsUnpinnedByForget() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onConnectByAddress("127.0.0.1:${mac.port}")
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }
            assertEquals("the Mac must be remembered", 1, vm.knownDeviceRows.size)

            vm.onDisconnect()
            idle()
            vm.onReconnect()
            await { vm.connectionState == ConnectionState.CONNECTED }
            assertEquals(ConnectionState.CONNECTED, vm.connectionState)

            val pins = FileTrustStore(File(app().filesDir, "trust"))
            assertNotNull(pins.pinned(mac.deviceId))
            vm.onForget()
            await { FileTrustStore(File(app().filesDir, "trust")).pinned(mac.deviceId) == null }
            assertNull(
                "Forget must remove the pin",
                FileTrustStore(File(app().filesDir, "trust")).pinned(mac.deviceId),
            )
        } finally {
            mac.close()
        }
    }

    @Test
    fun cancelWhileWaitingForTheMacLetsTheNextPairingStart() {
        val silent = TestMacResponder(autoConfirm = false).start()
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onDeviceTapped(FoundDevice("Silent", "on net", "127.0.0.1", silent.port, silent.deviceId))
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            assertEquals(PairingScreen.WAITING, vm.screen)
            Thread.sleep(200) // the io thread is now blocked reading the Mac's answer
            vm.onBackToWelcome()

            vm.onDeviceTapped(FoundDevice("Mac", "on net", "127.0.0.1", mac.port, mac.deviceId))
            await(5_000) { vm.screen == PairingScreen.SAS_CONFIRM }
            assertEquals(PairingScreen.SAS_CONFIRM, vm.screen)
            vm.onBackToWelcome()
        } finally {
            silent.close(); mac.close()
        }
    }

    @Test
    fun dropOfAnOldSessionDoesNotDisturbTheNewOne() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onDeviceTapped(FoundDevice("Mac", "on net", "127.0.0.1", mac.port, mac.deviceId))
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }

            // The drop is reported to a busy main thread, which first handles Disconnect + Reconnect.
            mac.dropConnections()
            Thread.sleep(500)
            vm.onDisconnect()
            vm.onReconnect()
            await { vm.connectionState == ConnectionState.CONNECTED }
            assertEquals(2, mac.acceptedCount)

            advance(3_100) // where the stale drop would have fired its own reconnect
            Thread.sleep(500)
            assertEquals("the old drop must not dial again", 2, mac.acceptedCount)
        } finally {
            mac.close()
        }
    }

    @Test
    fun clearingTheViewModelDoesNotBlockTheMainThread() {
        val silent = TestMacResponder(autoConfirm = false).start()
        try {
            val vm = newVm()
            val owner = ViewModelStore()
            ViewModelProvider(owner, viewModelFactory { initializer { vm } })[PairingViewModel::class.java]
            vm.onDeviceTapped(FoundDevice("Silent", "on net", "127.0.0.1", silent.port, silent.deviceId))
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            Thread.sleep(200) // the io thread is now blocked reading the Mac's answer

            val start = System.nanoTime()
            owner.clear()
            val elapsedMs = (System.nanoTime() - start) / 1_000_000
            assertTrue("onCleared runs on main and must not wait for io (was $elapsedMs ms)", elapsedMs < 1_000)
        } finally {
            silent.close()
        }
    }

    // ---- REAL QR dial building a live session --------------------------------------------------

    @Test
    fun realQrDecodeBuildsLiveSession() {
        val responder = LoopbackPairing(outcome = LoopbackOutcome.QR_PIN)
        responder.startResponder()
        try {
            val vm = newVm()
            vm.onScanQr()
            vm.onCameraGranted() // activeStore = productionStore → real (keepOpen) QR pair
            vm.onQrDecoded(responder.qrUri())
            await { vm.screen == PairingScreen.PAIRED || vm.screen == PairingScreen.FAILED }
            assertEquals(PairingScreen.PAIRED, vm.screen)
            await { vm.connectionState == ConnectionState.CONNECTED }
            vm.onDisconnect()
        } finally {
            responder.close()
        }
    }

    @Test
    fun reconnectWithNoRememberedDeviceIsNoOp() {
        val vm = newVm()
        // No remembered device and not a live real attempt → onReconnect's fallback returns quietly.
        vm.onReconnect()
        idle()
        assertEquals(PairingScreen.WELCOME, vm.screen)
    }

    @Test
    fun realPairThenDisconnectThenReconnectDirectDial() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onDeviceTapped(FoundDevice("Mac", "on net", "127.0.0.1", mac.port, mac.deviceId))
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }
            // Disconnect keeps the pin + remembered address → onReconnect direct-dials (accept #2).
            vm.onDisconnect()
            idle()
            assertEquals(ConnectionState.PAIRED_OFFLINE, vm.connectionState)
            vm.onReconnect()
            await { vm.connectionState == ConnectionState.CONNECTED }
            assertEquals(ConnectionState.CONNECTED, vm.connectionState)
            vm.onDisconnect()
        } finally {
            mac.close()
        }
    }

    /**
     * Known Devices list (this task) end-to-end off the VM's live state: a real pair surfaces exactly
     * one row for the remembered Mac; while CONNECTED it maps to Connected + offers Disconnect (not
     * Reconnect); after Disconnect it flips to a named-offline row offering Reconnect (not Disconnect);
     * Forget empties the list AND unpins (proved by the launch routing returning to Welcome). The list
     * overlay nav flag opens/closes independently of the underlying screen.
     */
    @Test
    fun knownDevicesListReflectsLiveStateAndForgetEmptiesIt() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            assertTrue("no roster yet → empty list", vm.knownDeviceRows.isEmpty())
            vm.onDeviceTapped(FoundDevice("Rey's MacBook Pro", "on net", "127.0.0.1", mac.port, mac.deviceId))
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }

            // The overlay nav flag opens/closes independently of the underlying paired screen.
            vm.openKnownDevices()
            assertTrue(vm.showKnownDevices)

            val live = vm.knownDeviceRows
            assertEquals(1, live.size)
            assertEquals("Rey's MacBook Pro", live[0].displayName)
            assertEquals(StatusKind.CONNECTED, live[0].statusKind)
            assertTrue(KnownDeviceAction.DISCONNECT in live[0].actions)
            assertFalse(KnownDeviceAction.RECONNECT in live[0].actions)

            vm.onDisconnect()
            idle()
            val offline = vm.knownDeviceRows
            assertEquals(1, offline.size)
            assertEquals(StatusKind.OFFLINE, offline[0].statusKind)
            assertTrue(KnownDeviceAction.RECONNECT in offline[0].actions)
            assertFalse(KnownDeviceAction.DISCONNECT in offline[0].actions)

            vm.closeKnownDevices()
            assertFalse(vm.showKnownDevices)

            // Forget unpins + clears the roster → the list empties AND the next launch onboards.
            vm.onForget()
            idle()
            assertTrue("Forget empties the Known Devices list", vm.knownDeviceRows.isEmpty())
            assertEquals(PairingScreen.WELCOME, vm.screen)
        } finally {
            mac.close()
        }
    }

    @Test
    fun liveSessionCapabilityToggleSendsUpdate() {
        val mac = TestMacResponder().start()
        try {
            val vm = newVm()
            vm.onConnectByAddress("127.0.0.1:${mac.port}")
            await { vm.screen == PairingScreen.SAS_CONFIRM }
            vm.onConfirm()
            await { vm.connectionState == ConnectionState.CONNECTED }
            // Toggling a capability on a live session recomputes + pushes a CapabilityUpdate + gates bridges.
            vm.setCapabilityIntent(ToggleableCapability.CLIPBOARD, true)
            idle()
            assertTrue(vm.clipboardShareAvailable)
            vm.sendClipboardToMac() // best-effort send over the live channel; must not throw
            vm.onCapabilitiesResumed()
            idle()
            vm.onDisconnect()
        } finally {
            mac.close()
        }
    }

    @Test
    fun debugAffordanceNavigation() {
        val vm = newVm()
        vm.onOpenScenarios()
        assertEquals(PairingScreen.DEV_SCENARIOS, vm.screen)
        vm.onOpenSelfTest()
        assertEquals(PairingScreen.SELF_TEST, vm.screen)
        vm.onBackToWelcome()
        assertEquals(PairingScreen.WELCOME, vm.screen)
    }

    // ---- Capability control center -------------------------------------------------------------

    @Test
    fun capabilityToggleIntentPersistsAndFeaturesNav() {
        val vm = newVm()
        vm.openFeatures()
        assertTrue(vm.showFeatures)
        vm.setCapabilityIntent(ToggleableCapability.CLIPBOARD, true)
        idle()
        assertEquals(true, vm.capabilityIntents[ToggleableCapability.CLIPBOARD])
        vm.setCapabilityIntent(ToggleableCapability.CLIPBOARD, false)
        idle()
        assertEquals(false, vm.capabilityIntents[ToggleableCapability.CLIPBOARD])
        vm.onCapabilitiesResumed()
        idle()
        vm.closeFeatures()
        assertFalse(vm.showFeatures)
        assertNull(vm.pendingCapabilityPrompt)
    }

    @Test
    fun clipboardAndFileShareGatedOnLiveSession() {
        val vm = newVm()
        // No session yet → the manual share affordances are unavailable.
        assertFalse(vm.clipboardShareAvailable)
        assertFalse(vm.filesShareAvailable)
        // These are best-effort no-ops without a session; they must not throw.
        vm.sendClipboardToMac()
        vm.clearFinishedTransfers()
        assertTrue(vm.fileTransfers.isEmpty())
    }

    @Test
    fun clearPendingCapabilityPromptClears() {
        val vm = newVm()
        vm.clearPendingCapabilityPrompt()
        assertNull(vm.pendingCapabilityPrompt)
    }

    // ---- QrToken parse sanity used by the VM's decode path -------------------------------------

    @Test
    fun qrTokenParseRoundTripsThroughDecode() {
        val responder = LoopbackPairing(outcome = LoopbackOutcome.QR_PIN)
        responder.startResponder()
        try {
            val token = QrToken.parse(responder.qrUri())
            assertEquals("127.0.0.1", token.host)
        } finally {
            responder.close()
        }
    }
}
