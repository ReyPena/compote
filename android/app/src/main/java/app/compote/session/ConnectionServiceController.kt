package app.compote.session

import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import app.compote.BuildConfig

/**
 * The seam the [app.compote.pairing.PairingViewModel] drives to run [CompoteConnectionService] for the
 * lifetime of a live session. Splits the pure start/stop DECISION ([shouldRun], unit-testable off
 * device) from the Android start/stop plumbing ([ensureRunning] / [stop]).
 *
 * Policy ([shouldRun]): the foreground service should run whenever the phone is CONNECTED or CONNECTING
 * (a reconnect in flight — kept running so a transient drop→reconnect doesn't briefly demote the process
 * and get it killed mid-reconnect). Any other state (PAIRED_OFFLINE / OFFLINE / pre-pairing) means no
 * live session to keep alive, so the service stops.
 *
 * The VM issues [ensureRunning] on a real-session adopt (always from the foreground on a cold start, so
 * the Android 12+ background-start restriction never applies) and [stop] on Disconnect / Forget / a
 * reconnect that finally fails / teardown. [ensureRunning] is idempotent.
 */
object ConnectionServiceController {

    internal const val EXTRA_DEVICE_NAME: String = "device_name"

    private const val TAG = "CompoteConnSvc"

    /**
     * Pure policy: does a foreground service belong up for [state]? True for CONNECTED (session live) and
     * CONNECTING (reconnect in flight); false otherwise. [realSession] gates out the DEBUG loopback pair,
     * which shows CONNECTED cosmetically but has no live peer/socket to keep a process up for.
     */
    fun shouldRun(state: ConnectionState, realSession: Boolean): Boolean =
        realSession && (state == ConnectionState.CONNECTED || state == ConnectionState.CONNECTING)

    /** Start (or refresh) the foreground service for a live session with [deviceName]. Idempotent. */
    fun ensureRunning(context: Context, deviceName: String?) {
        val intent = Intent(context, CompoteConnectionService::class.java)
            .putExtra(EXTRA_DEVICE_NAME, deviceName)
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }.onFailure { t ->
            if (BuildConfig.DEBUG) Log.d(TAG, "startForegroundService rejected: ${t.javaClass.simpleName}")
        }
    }

    /** Stop the foreground service (session ended). Safe to call when it isn't running. */
    fun stop(context: Context) {
        runCatching { context.stopService(Intent(context, CompoteConnectionService::class.java)) }
    }
}
