package app.compote.session

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager

/**
 * Reports the phone's live battery over a session sink. Registers an [Intent.ACTION_BATTERY_CHANGED]
 * receiver (the registration returns the current sticky value, so the first callback IS the initial
 * report), maps each reading to a [BatteryState], and — subject to [shouldSendBattery] — pushes a
 * `Battery` envelope through [sink]. Sends are throttled to the level/charging change or a
 * [BATTERY_MIN_INTERVAL_MS] quiet interval.
 *
 * Lifecycle discipline: [stop] unregisters the receiver and is idempotent; the reporter is created
 * only when the peer negotiated [Capabilities.BATTERY]. All state mutation happens on the (main)
 * thread the receiver is delivered on.
 */
class BatteryReporter(
    private val context: Context,
    private val sink: (app.compote.protocol.gen.Envelope) -> Unit,
    private val now: () -> Long = System::currentTimeMillis,
    private val minIntervalMs: Long = BATTERY_MIN_INTERVAL_MS,
) {
    private var receiver: BroadcastReceiver? = null
    private var lastSent: BatteryState? = null
    private var lastSentAt: Long = 0L

    /** Registers the battery receiver; the initial sticky broadcast triggers the first report. */
    fun start() {
        if (receiver != null) return
        val r = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) = onBatteryIntent(intent)
        }
        receiver = r
        // registerReceiver returns the current sticky Intent for a battery-changed filter → report now.
        val sticky = context.applicationContext.registerReceiver(
            r,
            IntentFilter(Intent.ACTION_BATTERY_CHANGED),
        )
        sticky?.let { onBatteryIntent(it) }
    }

    private fun onBatteryIntent(intent: Intent) {
        val state = readState(intent) ?: return
        val nowMs = now()
        if (shouldSendBattery(lastSent, lastSentAt, state, nowMs, minIntervalMs)) {
            sink(batteryEnvelope(state))
            lastSent = state
            lastSentAt = nowMs
        }
    }

    /** Idempotent: unregisters the receiver so a torn-down session leaks nothing. */
    fun stop() {
        receiver?.let { runCatching { context.applicationContext.unregisterReceiver(it) } }
        receiver = null
    }

    private companion object {
        fun readState(intent: Intent): BatteryState? {
            val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
            if (level < 0 || scale <= 0) return null
            val pct = (level * 100) / scale
            val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, BatteryManager.BATTERY_STATUS_UNKNOWN)
            val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                status == BatteryManager.BATTERY_STATUS_FULL
            val low = intent.getBooleanExtra(BatteryManager.EXTRA_BATTERY_LOW, false)
            return BatteryState(level = pct, charging = charging, low = low)
        }
    }
}
