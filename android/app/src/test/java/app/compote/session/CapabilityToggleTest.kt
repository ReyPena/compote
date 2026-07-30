package app.compote.session

import app.compote.protocol.gen.CapabilityRequest
import app.compote.protocol.gen.Envelope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicReference

/**
 * The pure capability-toggle logic (Android-free, unit-testable on the JVM): the intent∧granted
 * gating that decides the advertised/enabled set, the per-row status classifier, the CapabilityUpdate
 * payload build, the capability→permission mapping, and the inbound CapabilityRequest→prompt routing.
 * Discipline under test: a capability is advertised ONLY when its permission is actually granted
 * (clipboard is toggle-only), so the phone never over-claims to the Mac.
 */
class CapabilityToggleTest {

    // ---- enabled-set gating (intent ∧ granted) -------------------------------------------------

    @Test
    fun capabilityEnabledOnlyWhenIntentAndGranted() {
        // Toggle on but permission NOT granted → not enabled (no over-claim).
        assertFalse(isCapabilityEnabled(ToggleableCapability.CONTACTS, intentOn = true, granted = false))
        // Toggle off but permission granted → not enabled (intent gates too).
        assertFalse(isCapabilityEnabled(ToggleableCapability.CONTACTS, intentOn = false, granted = true))
        // Toggle on AND granted → enabled.
        assertTrue(isCapabilityEnabled(ToggleableCapability.CONTACTS, intentOn = true, granted = true))
    }

    @Test
    fun clipboardIsToggleOnlyNoPermission() {
        assertFalse(ToggleableCapability.CLIPBOARD.requiresPermission)
        // Clipboard needs no OS permission: intent ON alone enables it even with granted=false.
        assertTrue(isCapabilityEnabled(ToggleableCapability.CLIPBOARD, intentOn = true, granted = false))
        assertFalse(isCapabilityEnabled(ToggleableCapability.CLIPBOARD, intentOn = false, granted = false))
    }

    @Test
    fun enabledCapabilityIdsAlwaysIncludeBatteryAndGateTheRest() {
        val intents = mapOf(
            ToggleableCapability.CONTACTS to true, // granted below → enabled
            ToggleableCapability.PHOTOS to true, // NOT granted → dropped
            ToggleableCapability.CLIPBOARD to true, // no perm → enabled
            ToggleableCapability.NOTIFICATIONS to false, // intent off → excluded
        )
        val granted = setOf(ToggleableCapability.CONTACTS)
        val enabled = enabledCapabilityIds(intents, granted)
        // battery + ping are always-on producers; contacts (granted) + clipboard (toggle-only) enabled.
        assertEquals(setOf(Capabilities.BATTERY, Capabilities.PING, "contacts", "clipboard"), enabled)
    }

    @Test
    fun pingIsAdvertisedAsBareIdAndAlwaysOn() {
        assertEquals("ping", Capabilities.PING)
        // With every toggle off + nothing granted, the phone still advertises battery + ping.
        val enabled = enabledCapabilityIds(emptyMap(), granted = emptySet())
        assertEquals(setOf(Capabilities.BATTERY, Capabilities.PING), enabled)
    }

    @Test
    fun revokeDropsCapabilityOnRecompute() {
        val intents = mapOf(ToggleableCapability.CONTACTS to true)
        // Granted → advertised.
        assertTrue("contacts" in enabledCapabilityIds(intents, setOf(ToggleableCapability.CONTACTS)))
        // Same intent, permission revoked in system settings (recomputed on resume) → dropped.
        assertFalse("contacts" in enabledCapabilityIds(intents, granted = emptySet()))
    }

    // ---- per-row status classifier -------------------------------------------------------------

    @Test
    fun statusReflectsIntentGrantAndRevoke() {
        val c = ToggleableCapability.CONTACTS
        assertEquals(CapabilityStatus.OFF, capabilityStatus(c, intentOn = false, permissionGranted = true, wasEverGranted = true))
        assertEquals(CapabilityStatus.ON, capabilityStatus(c, intentOn = true, permissionGranted = true, wasEverGranted = true))
        assertEquals(CapabilityStatus.NEEDS_PERMISSION, capabilityStatus(c, intentOn = true, permissionGranted = false, wasEverGranted = false))
        assertEquals(CapabilityStatus.REVOKED, capabilityStatus(c, intentOn = true, permissionGranted = false, wasEverGranted = true))
        // Clipboard is ON whenever the toggle is on (never NEEDS_PERMISSION / REVOKED).
        assertEquals(CapabilityStatus.ON, capabilityStatus(ToggleableCapability.CLIPBOARD, intentOn = true, permissionGranted = false, wasEverGranted = false))
    }

    // ---- CapabilityUpdate payload --------------------------------------------------------------

    @Test
    fun capabilityUpdateEnvelopeCarriesSortedFullSet() {
        val env = capabilityUpdateEnvelope(setOf("contacts", Capabilities.BATTERY, "clipboard"))
        assertTrue(env.hasCapabilityUpdate())
        assertEquals(listOf("battery", "clipboard", "contacts"), env.capabilityUpdate.capabilitiesList)
        assertEquals(Envelope.BodyCase.CAPABILITY_UPDATE, env.bodyCase)
    }

    // ---- capability → permission mapping -------------------------------------------------------

    @Test
    fun runtimePermissionMappingIsSdkAware() {
        assertEquals(listOf(PERM_READ_CONTACTS), runtimePermissionsFor(ToggleableCapability.CONTACTS, sdkInt = 34))
        // MESSAGES requests all THREE SMS perms together (read + receive + SEND) so send actually works
        // on API 30+ — SEND_SMS is a runtime grant, not implied by READ/RECEIVE (§8.9).
        assertEquals(
            listOf(PERM_READ_SMS, PERM_RECEIVE_SMS, PERM_SEND_SMS),
            runtimePermissionsFor(ToggleableCapability.MESSAGES, sdkInt = 34),
        )
        // Photos need BOTH image + video reads on 33+ (the feature enumerates and offers video too);
        // Files use READ_MEDIA_VIDEO; storage below 33.
        assertEquals(
            listOf(PERM_READ_MEDIA_IMAGES, PERM_READ_MEDIA_VIDEO),
            runtimePermissionsFor(ToggleableCapability.PHOTOS, sdkInt = 33),
        )
        assertEquals(listOf(PERM_READ_MEDIA_VIDEO), runtimePermissionsFor(ToggleableCapability.FILES, sdkInt = 33))
        assertEquals(listOf(PERM_READ_EXTERNAL_STORAGE), runtimePermissionsFor(ToggleableCapability.PHOTOS, sdkInt = 32))
        // Notifications = listener access (not a runtime permission) and clipboard = none.
        assertTrue(runtimePermissionsFor(ToggleableCapability.NOTIFICATIONS, sdkInt = 34).isEmpty())
        assertTrue(runtimePermissionsFor(ToggleableCapability.CLIPBOARD, sdkInt = 34).isEmpty())
    }

    // ---- inbound CapabilityRequest → prompt routing --------------------------------------------

    @Test
    fun capabilityForRequestResolvesCanonicalIds() {
        assertEquals(ToggleableCapability.CONTACTS, capabilityForRequest("contacts"))
        assertEquals(ToggleableCapability.NOTIFICATIONS, capabilityForRequest(" Notifications "))
        // Unknown / non-promptable ids (battery/ping) are a no-op, never auto-enable.
        assertNull(capabilityForRequest("battery"))
        assertNull(capabilityForRequest("bogus"))
    }

    @Test
    fun inboundClipboardRequestSurfacesPromptButNeverAutoAdvertises() {
        // §8.4: an inbound request is advisory — it may only surface the UI, never enable a capability.
        val ui = capabilityRequestUi("clipboard")
        assertTrue("must surface the Features screen", ui.show)
        assertEquals(ToggleableCapability.CLIPBOARD, ui.highlight)
        // Clipboard is gate-less (requiresPermission=false), so if a request set intent it would be
        // advertised with zero consent. The request changes NO intent → clipboard stays un-advertised.
        val intentsUnchanged = ToggleableCapability.entries.associateWith { false }
        assertFalse("clipboard must NOT be advertised from a bare request",
            "clipboard" in enabledCapabilityIds(intentsUnchanged, granted = emptySet()))
        // Only an explicit user toggle-on enables it.
        val afterUserEnable = intentsUnchanged + (ToggleableCapability.CLIPBOARD to true)
        assertTrue("clipboard" in enabledCapabilityIds(afterUserEnable, granted = emptySet()))
    }

    @Test
    fun capabilityRequestPluginRoutesRequestedIdThroughRouter() {
        val seen = AtomicReference<String?>(null)
        val registry = PluginRegistry().apply { register(CapabilityRequestPlugin { seen.set(it) }) }
        val router = PacketRouter(registry)
        val env = Envelope.newBuilder()
            .setProtocolVersion(1)
            .setCapabilityRequest(CapabilityRequest.newBuilder().setCapability("contacts"))
            .build()
        router.route(env, object : PluginContext {
            override val deviceId: String = "mac-1"
            override fun send(envelope: Envelope) = Unit
        })
        assertEquals("contacts", seen.get())
    }
}
