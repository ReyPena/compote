package app.compote.session

import android.app.Application
import android.content.Intent
import android.os.BatteryManager
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import app.compote.protocol.gen.Envelope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

/** Robolectric coverage of [BatteryReporter]'s receiver registration + sticky-read reporting. */
@RunWith(RobolectricTestRunner::class)
class BatteryReporterTest {
    private val app: Application = ApplicationProvider.getApplicationContext()

    private fun batteryIntent(levelPct: Int, charging: Boolean): Intent =
        Intent(Intent.ACTION_BATTERY_CHANGED).apply {
            putExtra(BatteryManager.EXTRA_LEVEL, levelPct)
            putExtra(BatteryManager.EXTRA_SCALE, 100)
            putExtra(
                BatteryManager.EXTRA_STATUS,
                if (charging) BatteryManager.BATTERY_STATUS_CHARGING else BatteryManager.BATTERY_STATUS_DISCHARGING,
            )
            putExtra(BatteryManager.EXTRA_BATTERY_LOW, levelPct <= 15)
        }

    @Test
    fun startReadsStickyAndReportsInitial() {
        @Suppress("DEPRECATION")
        app.sendStickyBroadcast(batteryIntent(77, charging = true))
        val sent = ArrayList<Envelope>()
        var clock = 1_000L
        val reporter = BatteryReporter(app, sink = { sent.add(it) }, now = { clock })
        reporter.start()
        assertEquals(1, sent.size)
        assertTrue(sent.single().hasBattery())
        assertEquals(77, sent.single().battery.level)
        reporter.stop()
    }

    @Test
    fun subsequentBroadcastReportsOnChange() {
        @Suppress("DEPRECATION")
        app.sendStickyBroadcast(batteryIntent(50, charging = false))
        val sent = ArrayList<Envelope>()
        var clock = 0L
        val reporter = BatteryReporter(app, sink = { sent.add(it) }, now = { clock })
        reporter.start()
        assertEquals(1, sent.size)
        clock = 1_000L
        app.sendBroadcast(batteryIntent(49, charging = false)) // level changed → sends again
        shadowOf(Looper.getMainLooper()).idle() // deliver the async broadcast
        assertEquals(2, sent.size)
        assertEquals(49, sent.last().battery.level)
        reporter.stop()
    }

    @Test
    fun startIsIdempotentAndStopIsSafeTwice() {
        val reporter = BatteryReporter(app, sink = { })
        reporter.start()
        reporter.start() // no double-registration
        reporter.stop()
        reporter.stop() // idempotent
    }
}
