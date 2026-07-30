package app.compote.session

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat

/**
 * Live OS grant reads for the toggleable capabilities. Android-touching (kept out of the pure
 * [CapabilityToggle] core): CLIPBOARD needs no permission; NOTIFICATIONS checks notification-listener
 * access via [NotificationManagerCompat.getEnabledListenerPackages]; the rest check every runtime
 * permission from [runtimePermissionsFor] is [PackageManager.PERMISSION_GRANTED]. Re-read on
 * ON_RESUME so a revoke made in system settings flips the row and drops the capability.
 */
object CapabilityGrants {
    fun granted(context: Context, cap: ToggleableCapability): Boolean = when (cap) {
        ToggleableCapability.CLIPBOARD -> true
        ToggleableCapability.NOTIFICATIONS -> notificationAccessGranted(context)
        else -> runtimePermissionsFor(cap, Build.VERSION.SDK_INT).all { perm ->
            ContextCompat.checkSelfPermission(context, perm) == PackageManager.PERMISSION_GRANTED
        }
    }

    /** The set of capabilities currently granted at the OS level (for a full recompute on resume). */
    fun grantedSet(context: Context): Set<ToggleableCapability> =
        ToggleableCapability.entries.filterTo(HashSet()) { granted(context, it) }

    /** Whether this app currently holds notification-listener access (the Notifications capability). */
    fun notificationAccessGranted(context: Context): Boolean =
        NotificationManagerCompat.getEnabledListenerPackages(context).contains(context.packageName)
}
