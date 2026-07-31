package app.compote.session

import app.compote.protocol.gen.CapabilityUpdate
import app.compote.protocol.gen.Envelope

/**
 * A user-facing capability the Features / Permissions control center exposes as an independent toggle
 * (Notifications, Messages, Contacts, Files, Photos, Clipboard). Each maps to a canonical lowercase
 * wire id (PROTOCOL.md §8.1) and — for all but [CLIPBOARD] — an Android permission that MUST be
 * granted before the capability may be advertised/active (no over-claim to the Mac).
 */
enum class ToggleableCapability(val id: String) {
    NOTIFICATIONS("notifications"),
    MESSAGES("messages"),
    CONTACTS("contacts"),
    FILES("files"),
    PHOTOS("photos"),
    CLIPBOARD("clipboard"),
    ;

    /** Clipboard is an app-level enable — no OS permission gates it (PROTOCOL.md §8.1). */
    val requiresPermission: Boolean get() = this != CLIPBOARD

    public companion object {
        /** Resolves a canonical id (case/space-insensitive) to a capability, or null if unrecognized. */
        public fun fromId(id: String): ToggleableCapability? =
            entries.firstOrNull { it.id == id.trim().lowercase() }
    }
}

/**
 * Whether the Messages/SMS capability is compiled into THIS build. SMS ships in the sideload/`full`
 * product flavor ONLY (READ_SMS/RECEIVE_SMS/SEND_SMS are Google-Play-restricted; PROTOCOL.md §8.9),
 * so the value is provided by the flavor seam [smsSupport]: `full` reports available, `play` reports
 * unavailable. Shared code (e.g. the Features screen) reads this to hide/disable the Messages row in
 * the Play flavor, and the Play merged manifest carries ZERO SMS permissions (they live only in
 * `src/full`).
 */
public val MESSAGES_SUPPORTED_IN_BUILD: Boolean get() = smsSupport.available

// Runtime permission ids as literals (kept off android.Manifest so the mapping is JVM-testable).
public const val PERM_READ_SMS: String = "android.permission.READ_SMS"
public const val PERM_RECEIVE_SMS: String = "android.permission.RECEIVE_SMS"
public const val PERM_SEND_SMS: String = "android.permission.SEND_SMS"
public const val PERM_READ_CONTACTS: String = "android.permission.READ_CONTACTS"
public const val PERM_READ_MEDIA_IMAGES: String = "android.permission.READ_MEDIA_IMAGES"
public const val PERM_READ_MEDIA_VIDEO: String = "android.permission.READ_MEDIA_VIDEO"
public const val PERM_READ_EXTERNAL_STORAGE: String = "android.permission.READ_EXTERNAL_STORAGE"

/** Android 13 (Tiramisu): the granular READ_MEDIA_* permissions replace READ_EXTERNAL_STORAGE. */
private const val SDK_TIRAMISU = 33

/**
 * The Android runtime permissions that gate [cap] on this [sdkInt] (PROTOCOL.md §8.1). NOTIFICATIONS
 * is notification-listener access (granted via a Settings deep link, NOT a runtime permission) and
 * CLIPBOARD needs none, so both return empty. Photos/Files use the granular READ_MEDIA_* on 33+ and
 * fall back to READ_EXTERNAL_STORAGE below. Pure/Android-free (literal ids + an int) so it is
 * unit-testable on the JVM.
 */
public fun runtimePermissionsFor(cap: ToggleableCapability, sdkInt: Int): List<String> = when (cap) {
    ToggleableCapability.NOTIFICATIONS -> emptyList()
    ToggleableCapability.CLIPBOARD -> emptyList()
    // All THREE SMS perms are requested together (same SMS permission group) so sending actually works:
    // SEND_SMS is a distinct runtime grant on API 30+, so omitting it makes every SmsManager.send throw
    // SecurityException while `messages` is advertised on read+receive alone (over-claim). CapabilityGrants
    // requires ALL of these granted before MESSAGES is enabled/advertised.
    ToggleableCapability.MESSAGES -> listOf(PERM_READ_SMS, PERM_RECEIVE_SMS, PERM_SEND_SMS)
    ToggleableCapability.CONTACTS -> listOf(PERM_READ_CONTACTS)
    ToggleableCapability.PHOTOS ->
        if (sdkInt >= SDK_TIRAMISU) listOf(PERM_READ_MEDIA_IMAGES, PERM_READ_MEDIA_VIDEO) else listOf(PERM_READ_EXTERNAL_STORAGE)
    ToggleableCapability.FILES ->
        if (sdkInt >= SDK_TIRAMISU) listOf(PERM_READ_MEDIA_VIDEO) else listOf(PERM_READ_EXTERNAL_STORAGE)
}

/**
 * Whether a single [cap] is enabled: its toggle [intentOn] AND (it needs no OS permission — clipboard —
 * OR its permission is [granted]). This is the ONLY gate; a toggle-on-but-ungranted capability is never
 * enabled (no over-claim).
 */
public fun isCapabilityEnabled(cap: ToggleableCapability, intentOn: Boolean, granted: Boolean): Boolean =
    intentOn && (!cap.requiresPermission || granted)

/**
 * The FULL set of capability ids the phone currently has ENABLED+GRANTED — feeds
 * [Identity.outgoing_capabilities] on the next connect AND every live [CapabilityUpdate]. [alwaysOn]
 * are the non-toggleable producers (battery + ping liveness) that are always advertised. A toggleable
 * capability appears ONLY when [isCapabilityEnabled] holds, so a revoke recomputed on resume drops it.
 */
public fun enabledCapabilityIds(
    intents: Map<ToggleableCapability, Boolean>,
    granted: Set<ToggleableCapability>,
    alwaysOn: Set<String> = setOf(Capabilities.BATTERY, Capabilities.PING),
): Set<String> {
    val toggled = ToggleableCapability.entries
        .filter { isCapabilityEnabled(it, intents[it] == true, it in granted) }
        .map { it.id }
    return alwaysOn + toggled
}

/** The live control-center status of one capability row (text-labeled, never color-alone in the UI). */
public enum class CapabilityStatus { OFF, ON, NEEDS_PERMISSION, REVOKED }

/**
 * Classifies a row: OFF (toggle off), ON (enabled+granted, or clipboard toggle-on), NEEDS_PERMISSION
 * (toggle on, permission never granted) or REVOKED (toggle on, was granted then turned off in system
 * settings — surfaced on ON_RESUME). Pure so the NEEDS_PERMISSION vs REVOKED distinction is testable.
 */
public fun capabilityStatus(
    cap: ToggleableCapability,
    intentOn: Boolean,
    permissionGranted: Boolean,
    wasEverGranted: Boolean,
): CapabilityStatus = when {
    !intentOn -> CapabilityStatus.OFF
    !cap.requiresPermission -> CapabilityStatus.ON
    permissionGranted -> CapabilityStatus.ON
    wasEverGranted -> CapabilityStatus.REVOKED
    else -> CapabilityStatus.NEEDS_PERMISSION
}

/**
 * The recovery affordance a Features row offers when its permission is missing (task §3). A
 * denied/revoked capability must never be a silently-stuck toggle: [GRANT] re-runs the grant flow
 * (the runtime ask, or the notification-listener settings deep link) for a first-time denial;
 * [OPEN_SETTINGS] deep-links to the app's system settings for a REVOKED grant, where an in-app
 * re-request would be auto-denied so the honest path is the OS settings page. [NONE] for a healthy
 * On/Off row.
 */
public enum class CapabilityRecovery { NONE, GRANT, OPEN_SETTINGS }

/**
 * Maps a row's live [CapabilityStatus] to its recovery affordance (task §3). Pure so the routing —
 * re-request vs open-settings — is unit-testable without a device.
 */
public fun capabilityRecovery(status: CapabilityStatus): CapabilityRecovery = when (status) {
    CapabilityStatus.NEEDS_PERMISSION -> CapabilityRecovery.GRANT
    CapabilityStatus.REVOKED -> CapabilityRecovery.OPEN_SETTINGS
    CapabilityStatus.OFF, CapabilityStatus.ON -> CapabilityRecovery.NONE
}

/**
 * Builds the [CapabilityUpdate] [Envelope] carrying the FULL current enabled set (not a delta,
 * §8.3), sorted for a stable wire order. Pure/Android-free.
 */
public fun capabilityUpdateEnvelope(enabled: Set<String>): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setCapabilityUpdate(CapabilityUpdate.newBuilder().addAllCapabilities(enabled.sorted()))
        .build()

/**
 * Pure routing for an inbound `CapabilityRequest` (Mac→phone, §8.4): maps the requested id to the
 * toggleable capability whose OS prompt the phone should surface. Returns null for an unrecognized id
 * or one with no user-grantable prompt (battery/ping) — a no-op, NEVER an auto-enable.
 */
public fun capabilityForRequest(capabilityId: String): ToggleableCapability? =
    ToggleableCapability.fromId(capabilityId)

/**
 * The ONLY effects an inbound advisory `CapabilityRequest` (§8.4) may have on the phone: [show] the
 * Features screen and [highlight] the requested capability so the USER can choose to enable it. It
 * carries NO enable/toggle — the request must never set any capability's intent, not even a gate-less
 * one like clipboard (that would advertise the capability to the Mac with zero phone-side consent).
 * The authoritative result is whatever the user does next, reported in the next `CapabilityUpdate`.
 */
public data class CapabilityRequestUi(val show: Boolean, val highlight: ToggleableCapability?)

/** Decides the (consent-preserving) UI response to an inbound request: surface + highlight only. */
public fun capabilityRequestUi(capabilityId: String): CapabilityRequestUi {
    val cap = capabilityForRequest(capabilityId)
    return CapabilityRequestUi(show = cap != null, highlight = cap)
}
