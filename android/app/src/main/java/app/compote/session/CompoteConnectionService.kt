package app.compote.session

import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import app.compote.BuildConfig

/**
 * The started + foreground [Service] that keeps the live Compote session alive while the Activity is
 * backgrounded or stopped (architect P0-2: "no foreground service — link dies on backgrounding").
 *
 * The pinned-mTLS session's reader/writer threads (owned by [SessionChannel]) and the notification
 * listener bridge are process-scoped, not Activity-scoped; the failure mode P0-2 describes is Android
 * killing/deprioritising the backgrounded PROCESS (and cutting its socket). Running this foreground
 * service for the whole time a session is live/reconnecting holds the process at foreground importance,
 * so those threads keep running and the link survives backgrounding.
 *
 * It carries NO session object itself — ownership stays with the [app.compote.pairing.PairingViewModel]'s
 * [ConnectionCoordinator] (process-scoped). The service exists purely to pin the process up and post the
 * required ongoing notification. It is driven through [ConnectionServiceController]; the VM calls
 * [ConnectionServiceController.ensureRunning] the moment a real session is adopted (from the foreground,
 * so the Android 12+ background-start restriction never applies) and keeps it running across a transient
 * drop→reconnect, then stops it on Disconnect / Forget / a reconnect that finally fails / VM teardown.
 *
 * Android 14 requires a declared `foregroundServiceType`: we use `connectedDevice` (a device-to-device
 * link), whose prerequisite is already satisfied by the existing `CHANGE_WIFI_MULTICAST_STATE`
 * permission — so no NEW capability permission is needed beyond `FOREGROUND_SERVICE` +
 * `FOREGROUND_SERVICE_CONNECTED_DEVICE`.
 *
 * PRIVACY: logs nothing but content-free debug breadcrumbs under [BuildConfig.DEBUG].
 */
class CompoteConnectionService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val deviceName = intent?.getStringExtra(ConnectionServiceController.EXTRA_DEVICE_NAME)
        val notification = ConnectionNotification.build(this, deviceName)
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    ConnectionNotification.NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
            } else {
                startForeground(ConnectionNotification.NOTIFICATION_ID, notification)
            }
        }.onFailure { t ->
            // Android 12+ can reject a background foreground-service launch
            // (ForegroundServiceStartNotAllowedException). The session threads keep running regardless;
            // stop self so we don't linger half-started. Never crash the process over the notice.
            if (BuildConfig.DEBUG) Log.d(TAG, "startForeground rejected: ${t.javaClass.simpleName}")
            stopSelf()
        }
        // Do NOT auto-restart into a session-less service if the process is killed: without the in-process
        // session there is nothing to keep alive, and the VM re-issues start() on the next launch/reconnect.
        return START_NOT_STICKY
    }

    private companion object {
        const val TAG = "CompoteConnSvc"
    }
}
