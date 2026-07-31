package app.compote.settings

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.foundation.shape.RoundedCornerShape
import app.compote.pairing.PairingViewModel
import app.compote.session.CapabilityRecovery
import app.compote.session.CapabilityStatus
import app.compote.session.MESSAGES_SUPPORTED_IN_BUILD
import app.compote.session.ToggleableCapability
import app.compote.session.capabilityRecovery
import app.compote.session.capabilityStatus
import app.compote.session.runtimePermissionsFor
import app.compote.ui.theme.CompoteTheme

/**
 * Features & Permissions control center (Task 2 §1). One row per capability with an independent
 * TOGGLE + a text-labeled status (Off / On / Needs permission / Revoked). Turning a row ON persists
 * the intent and requests ONLY that capability's Android permission; the capability is advertised to
 * the Mac (via the handshake + a live `CapabilityUpdate`) ONLY once its permission is granted (no
 * over-claim). Clipboard is toggle-only (no OS permission). The live grant state is re-read on every
 * ON_RESUME, so a revoke in system settings flips the row and drops the capability.
 *
 * Also the landing for a Mac-triggered `CapabilityRequest`: [PairingViewModel.pendingCapabilityPrompt]
 * queues one capability whose grant flow auto-launches once (it never auto-enables — the user grants).
 */
@Composable
fun FeaturesScreen(vm: PairingViewModel, onBack: () -> Unit) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current

    // A runtime-permission ask for the capability currently being turned on. The result recomputes
    // the live grant state (which re-advertises to the Mac iff the enabled set changed).
    val permLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { vm.onCapabilitiesResumed() }

    // Surfaces THIS capability's grant flow: a runtime ask, the notification-listener settings
    // deep link, or a no-op for clipboard. Never enables the capability directly.
    fun requestGrant(cap: ToggleableCapability) {
        when (cap) {
            ToggleableCapability.CLIPBOARD -> Unit // app-level enable; no OS permission
            ToggleableCapability.NOTIFICATIONS -> {
                // ACTION_NOTIFICATION_LISTENER_SETTINGS; grant is verified on ON_RESUME.
                runCatching {
                    context.startActivity(
                        Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS),
                    )
                }
            }
            else -> {
                val perms = runtimePermissionsFor(cap, Build.VERSION.SDK_INT)
                if (perms.isNotEmpty()) permLauncher.launch(perms.toTypedArray())
            }
        }
    }

    // Toggle handler: ON persists intent + requests the permission (if not already granted); OFF drops.
    // This is the ONLY path that enables a capability — always a deliberate user action.
    fun onToggle(cap: ToggleableCapability, on: Boolean) {
        if (cap == vm.pendingCapabilityPrompt) vm.clearPendingCapabilityPrompt()
        vm.setCapabilityIntent(cap, on)
        if (on && cap.requiresPermission && cap !in vm.capabilityGranted) requestGrant(cap)
    }

    // Recovery for a denied/revoked row (task §3): re-run the grant flow for a first-time denial, or
    // deep-link to the app's system settings for a REVOKED grant (an in-app re-request auto-denies).
    fun recover(cap: ToggleableCapability, recovery: CapabilityRecovery) {
        when (recovery) {
            CapabilityRecovery.GRANT -> requestGrant(cap)
            CapabilityRecovery.OPEN_SETTINGS -> openAppDetailsSettings(context)
            CapabilityRecovery.NONE -> Unit
        }
    }

    // A Mac `CapabilityRequest` (§8.4) is advisory: it ONLY brings us here and highlights the row
    // below — it NEVER sets intent or launches a grant (that would enable gate-less caps like
    // clipboard with no consent). The user must toggle it themselves.

    // Re-check granted state on ON_RESUME so a system-settings revoke/grant flips rows live.
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) vm.onCapabilitiesResumed()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text(
            "Features & Permissions",
            style = MaterialTheme.typography.headlineMedium,
            modifier = Modifier.semantics { heading() },
        )
        Text(
            "Turn on what you want to share with your Mac. Each switch asks only for that permission, " +
                "and nothing is shared until you grant it.",
            style = MaterialTheme.typography.bodyLarge,
        )

        ToggleableCapability.entries.forEach { cap ->
            val meta = capabilityMeta(cap)
            val available = cap != ToggleableCapability.MESSAGES || MESSAGES_SUPPORTED_IN_BUILD
            val intentOn = vm.capabilityIntents[cap] == true
            val status = capabilityStatus(
                cap = cap,
                intentOn = intentOn,
                permissionGranted = cap in vm.capabilityGranted,
                wasEverGranted = cap in vm.capabilityEverGranted,
            )
            val requested = cap == vm.pendingCapabilityPrompt
            val subtitle = buildString {
                append(if (available) meta.subtitle else meta.subtitle + " " + PLAY_NOTE)
                if (requested && status != CapabilityStatus.ON) append(" ").append(MAC_ASK_NOTE)
            }
            val recovery = capabilityRecovery(status)
            CapabilityRow(
                title = meta.title,
                subtitle = subtitle,
                checked = intentOn,
                enabled = available,
                requested = requested,
                status = status,
                recovery = recovery,
                onToggle = { on -> onToggle(cap, on) },
                onRecover = { recover(cap, recovery) },
            )
        }

        TextButton(onClick = onBack, modifier = Modifier.heightIn(min = 48.dp)) { Text("Back") }
    }
}

/** Google Play SMS/Call-Log policy note surfaced on the Messages row (full/sideload builds only). */
private const val PLAY_NOTE = "Available in the sideloaded build only (Google Play SMS policy)."

/** Shown on a row your Mac asked to enable (§8.4) — advisory only; you still choose to turn it on. */
private const val MAC_ASK_NOTE = "Your Mac asked to turn this on."

internal data class CapabilityMeta(val title: String, val subtitle: String)

/**
 * Per-capability copy. The subtitle states WHY the permission is needed in one plain line (design
 * A6 — "so granting feels safe"): what Compote reads and that it only ever goes to your paired Mac.
 */
internal fun capabilityMeta(cap: ToggleableCapability): CapabilityMeta = when (cap) {
    ToggleableCapability.NOTIFICATIONS ->
        CapabilityMeta("Notifications", "Reads your notifications so they show up on your Mac.")
    ToggleableCapability.MESSAGES ->
        CapabilityMeta("Messages (SMS)", "Reads & sends SMS so you can text from your Mac.")
    ToggleableCapability.CONTACTS ->
        CapabilityMeta("Contacts", "Reads your contacts so names appear on your Mac.")
    ToggleableCapability.FILES ->
        CapabilityMeta("Files", "Lets you browse and transfer your phone's files from your Mac.")
    ToggleableCapability.PHOTOS ->
        CapabilityMeta("Photos", "Reads your photos so you can view and save them on your Mac.")
    ToggleableCapability.CLIPBOARD ->
        CapabilityMeta(
            "Clipboard",
            "Sync clipboard between phone and Mac. No permission needed. Android only lets apps read " +
                "the clipboard while open, so phone → Mac syncs while Compote is on screen (or tap " +
                "“Send clipboard to Mac”); Mac → phone applies next time you open Compote.",
        )
}

private fun statusLabel(status: CapabilityStatus): String = when (status) {
    CapabilityStatus.OFF -> "Off"
    CapabilityStatus.ON -> "On"
    CapabilityStatus.NEEDS_PERMISSION -> "Needs permission"
    CapabilityStatus.REVOKED -> "Revoked"
}

/** The recovery button label for a denied/revoked row (task §3); null when there's nothing to recover. */
internal fun recoveryLabel(recovery: CapabilityRecovery): String? = when (recovery) {
    CapabilityRecovery.GRANT -> "Grant permission"
    CapabilityRecovery.OPEN_SETTINGS -> "Open settings"
    CapabilityRecovery.NONE -> null
}

/**
 * The honest one-line explanation shown above the recovery button (task §3) so the user knows WHY the
 * row isn't working and what re-enables it — never a silently-stuck toggle. Null for healthy rows.
 */
internal fun recoveryNote(status: CapabilityStatus): String? = when (status) {
    CapabilityStatus.NEEDS_PERMISSION ->
        "It's on, but Android hasn't granted the permission yet — it won't work until you allow it."
    CapabilityStatus.REVOKED ->
        "The permission was turned off in Settings, so this stopped working. Re-allow it to continue."
    CapabilityStatus.OFF, CapabilityStatus.ON -> null
}

/** Opens this app's system settings page so a REVOKED permission can be re-allowed (task §3). */
private fun openAppDetailsSettings(context: android.content.Context) {
    runCatching {
        context.startActivity(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")),
        )
    }
}

/** A text-labeled status chip (never color-alone, §7.9): the label itself carries the meaning. */
@Composable
private fun CapabilityStatusChip(status: CapabilityStatus) {
    val scheme = MaterialTheme.colorScheme
    val statusColors = CompoteTheme.status
    val (bg, fg) = when (status) {
        CapabilityStatus.ON -> scheme.primaryContainer to scheme.onPrimaryContainer
        // Permission-denied = amber "needs attention" (matches macOS), NOT red — red is reserved for
        // true error/destructive. The label still carries the meaning (§7.9), amber ink AA on the fill.
        CapabilityStatus.REVOKED, CapabilityStatus.NEEDS_PERMISSION ->
            statusColors.amberContainer to statusColors.amberOnContainer
        CapabilityStatus.OFF -> scheme.surfaceVariant to scheme.onSurfaceVariant
    }
    Surface(color = bg, contentColor = fg, shape = RoundedCornerShape(50)) {
        Text(
            statusLabel(status),
            style = MaterialTheme.typography.labelMedium,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
        )
    }
}

/**
 * One capability row: title + subtitle + a text status chip + a [Switch]. The whole card is one
 * toggleable a11y node reading "<title>, <status>" so a screen reader announces it as a single switch
 * target and UI tests can tap the title to flip the toggle and read its checked state.
 */
@Composable
private fun CapabilityRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    enabled: Boolean,
    requested: Boolean,
    status: CapabilityStatus,
    recovery: CapabilityRecovery,
    onToggle: (Boolean) -> Unit,
    onRecover: () -> Unit,
) {
    // A Mac-requested row gets an emphasized outline so the user can see which one to enable.
    val highlight = if (requested) {
        Modifier.border(
            BorderStroke(2.dp, MaterialTheme.colorScheme.primary),
            RoundedCornerShape(12.dp),
        )
    } else {
        Modifier
    }
    Card(Modifier.fillMaxWidth().then(highlight)) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            // Only the title/chip/switch header is the toggle target + single a11y node, so the
            // recovery button below stays independently reachable (never swallowed by the toggle).
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .toggleable(
                        value = checked,
                        enabled = enabled,
                        role = Role.Switch,
                        onValueChange = onToggle,
                    )
                    .clearAndSetSemantics {
                        contentDescription = "$title, ${statusLabel(status)}"
                        role = Role.Switch
                        toggleableState = if (checked) ToggleableState.On else ToggleableState.Off
                    },
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(title, style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
                CapabilityStatusChip(status)
                // null onCheckedChange: the header row is the toggle target (single a11y node).
                Switch(checked = checked, onCheckedChange = null, enabled = enabled)
            }
            Text(subtitle, style = MaterialTheme.typography.bodyMedium)
            // Task §3 — a denied/revoked row is never silently stuck: an honest note + a recovery
            // action (re-request, or a deep link to system settings). Teal-outlined (brand accent).
            val label = recoveryLabel(recovery)
            if (label != null) {
                recoveryNote(status)?.let {
                    // Amber warn text (matches macOS + the chip), AA on the card surface — not red.
                    Text(it, style = MaterialTheme.typography.bodyMedium, color = CompoteTheme.status.amberOnContainer)
                }
                OutlinedButton(onClick = onRecover, modifier = Modifier.heightIn(min = 48.dp)) {
                    Text(label)
                }
            }
        }
    }
}
