package app.compote.pairing

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import app.compote.BuildConfig
import app.compote.MainActivity
import app.compote.protocol.gen.Identity
import app.compote.session.BatteryReporter
import app.compote.session.Capabilities
import app.compote.session.CapabilityGrants
import app.compote.session.CapabilityPreferenceStore
import app.compote.session.CapabilityRequestPlugin
import app.compote.session.ClipboardBridge
import app.compote.session.ClipboardPlugin
import app.compote.session.FilePlugin
import app.compote.session.FileTransferBridge
import app.compote.session.FileTransferInfo
import app.compote.session.ConnectionCoordinator
import app.compote.session.ConnectionServiceController
import app.compote.session.NotificationBridge
import app.compote.session.NotificationPlugin
import app.compote.session.ContactsBridge
import app.compote.session.ContactsPlugin
import app.compote.session.PhotoBridge
import app.compote.session.PhotoPlugin
import app.compote.session.ConnectionState
import app.compote.session.DeviceMetadata
import app.compote.session.PluginRegistry
import app.compote.session.SessionChannel
import app.compote.session.ToggleableCapability
import app.compote.session.smsSupport
import app.compote.session.buildLocalIdentity
import app.compote.session.capabilityForRequest
import app.compote.session.capabilityUpdateEnvelope
import app.compote.session.deviceMetadata
import app.compote.session.enabledCapabilityIds
import app.compote.session.sessionIsStale
import app.compote.session.shouldAdoptInbound
import app.compote.session.BatteryPlugin
import app.compote.transport.DeviceIdentity
import app.compote.transport.FileTrustStore
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.Pairing
import app.compote.transport.PairingResult
import app.compote.transport.PendingPairing
import app.compote.transport.QrToken
import app.compote.transport.Session
import app.compote.transport.TrustStore
import javax.net.ssl.SSLSocket
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

/** The screens of the pairing flow (plus the debug routes). */
enum class PairingScreen {
    WELCOME,
    CAMERA_PRIMING, // A2 — in-context camera rationale before the OS permission dialog
    QR_SCANNER, // A3 — CameraX + ML Kit scanner
    QR_PAIRING, // P  — QR pairing in progress (no digit compare)
    DISCOVERING,
    SAS_CONFIRM,
    WAITING,
    PAIRED,
    KNOWN_DEVICE, // relaunch landing when already paired — shows the remembered device + auto-reconnect
    PERMISSION_HUB, // A8 — resumable grant-at-first-use hub (§7.3), landing target after A7
    TROUBLESHOOTER, // T  — device-not-found ladder
    FAILED_MISMATCH, // FR — codes didn't match / rejected
    FAILED_EXPIRED, // F1 — code expired / timeout
    FAILED_IDENTITY, // F3 — this device's identity has changed
    FAILED, // generic (unexpected protocol errors)
    SELF_TEST,
    DEV_SCENARIOS, // debug: pick a failure outcome to drive on-device
}

/**
 * A discovered peer row for D1. [host]/[port] are set for a REAL (NsdManager-resolved or manual-IP)
 * peer so a tap dials it; they are null for the DEBUG loopback row (which dials the in-process
 * responder instead).
 */
data class FoundDevice(
    val name: String,
    val subtitle: String,
    val host: String? = null,
    val port: Int = 0,
    /** Stable GUID pin key (TXT `did` / service name); INTERNAL — never shown, [name] is displayed. */
    val deviceId: String? = null,
)

/**
 * The live grant state a permission-hub (A8) feature row displays. Text-labeled, never color-only
 * (§7.9): the chip's label IS the state. [NOT_YET] = never granted (grant-at-first-use); [REVOKED] =
 * was granted, then turned off in system settings (detected on ON_RESUME); [OPTIONAL] = a nicety with
 * no runtime permission that the user hasn't opted into yet; [GRANTED] = live-on.
 */
enum class PermStatus { GRANTED, NOT_YET, OPTIONAL, REVOKED }

/**
 * Pure classifier for the "Notifications on Mac" row (POST_NOTIFICATIONS on Android 13+). Kept
 * Android-free so the NOT_YET vs REVOKED distinction is unit-testable without a device. [enabled]
 * is the live system state; [wasEverGranted] is remembered across resumes so a grant-then-revoke in
 * system settings surfaces as REVOKED rather than a bland NOT_YET when the user returns.
 */
internal fun notificationStatus(enabled: Boolean, wasEverGranted: Boolean): PermStatus = when {
    enabled -> PermStatus.GRANTED
    wasEverGranted -> PermStatus.REVOKED
    else -> PermStatus.NOT_YET
}

/**
 * Pure classifier for the "Reliability (battery optimization)" row. This is optional (never blocks):
 * GRANTED once the app is exempt from battery optimization, OPTIONAL otherwise.
 */
internal fun batteryOptStatus(ignoringOptimizations: Boolean): PermStatus =
    if (ignoringOptimizations) PermStatus.GRANTED else PermStatus.OPTIONAL

/**
 * Pure mapping from a completed [PairingResult] to the screen it should land on. Extracted so the
 * VM's state machine can be unit-tested on the JVM without an Android [Looper]. The identity-changed
 * and reject paths NEVER pin (only the [PairingResult.PINNED] happy path writes the trust store);
 * this function only chooses a screen and mutates nothing.
 */
internal fun screenForResult(result: PairingResult): PairingScreen = when (result) {
    PairingResult.PINNED -> PairingScreen.PAIRED
    PairingResult.REJECTED_LOCALLY,
    PairingResult.REJECTED_BY_PEER,
    PairingResult.FINGERPRINT_MISMATCH,
    -> PairingScreen.FAILED_MISMATCH
    PairingResult.IDENTITY_CHANGED -> PairingScreen.FAILED_IDENTITY
    PairingResult.TIMEOUT -> PairingScreen.FAILED_EXPIRED
    PairingResult.INVALID_TOKEN,
    PairingResult.COMMIT_FAILED,
    PairingResult.RATE_LIMITED,
    PairingResult.PROTOCOL_ERROR,
    -> PairingScreen.FAILED
}

/** Parses a "host" or "host:port" manual entry (IPv6 in `[...]:port`). Null if unusable. */
internal fun parseManualEndpoint(input: String): FoundDevice? {
    val s = input.trim()
    if (s.isEmpty()) return null
    val host: String
    val port: Int
    if (s.startsWith("[")) {
        val close = s.indexOf(']')
        if (close <= 0 || close + 1 >= s.length || s[close + 1] != ':') return null
        host = s.substring(1, close)
        port = s.substring(close + 2).toIntOrNull() ?: return null
    } else {
        val colon = s.lastIndexOf(':')
        if (colon <= 0) return null
        host = s.substring(0, colon)
        port = s.substring(colon + 1).toIntOrNull() ?: return null
    }
    if (port !in 1..65535 || host.isBlank()) return null
    return FoundDevice(host, "manual address", host, port)
}

/** Default discovery-empty delay before surfacing the troubleshooter entry (design D1: ~10–15s). */
private const val DISCOVERY_TIMEOUT_MS_DEFAULT = 12_000L

/** Best-effort single reconnect delay after a live session drops (task §5, minimal backoff). */
private const val RECONNECT_DELAY_MS = 3_000L

/** Bounded window to mDNS-discover a remembered peer on relaunch before surfacing "<name> · offline". */
private const val KNOWN_DEVICE_DISCOVERY_MS = 12_000L

/**
 * Short connect timeout for the direct-dial fast path to a remembered peer's stored last-known
 * address (task §3): a stale / unreachable stored IP fails fast (~2.5s) so the mDNS discovery
 * fallback kicks in quickly instead of parking the reconnect on the full connect budget.
 */
private const val DIRECT_RECONNECT_CONNECT_TIMEOUT_MS = 2_500

/** Bounded window to mDNS-resolve a QR `.local` endpoint to a numeric IP before falling back to DNS. */
private const val QR_NSD_RESOLVE_MS = 6_000L

/** Bounded blocking `getByName` fallback for a QR `.local`/hostname endpoint (fail clean, never hang). */
private const val QR_DNS_RESOLVE_MS = 5_000L

/**
 * Drives the pairing flow. The PRODUCTION path is the REAL network: [NsdDiscovery] populates D1 with
 * `_compote._tcp` peers and [PeerDial] dials a resolved / QR / manual-IP endpoint over a real TLS 1.3
 * socket into [app.compote.transport.Connection.establishOrPair] as INITIATOR. The app's identity is
 * loaded ONCE from the [IdentityStore] (stable cert DER + deviceId across launches) and pins land in a
 * persistent [FileTrustStore].
 *
 * The in-process [LoopbackPairing] responder and the dev scenarios are DEBUG-only ([BuildConfig.DEBUG]
 * guards every reference), retained solely so the Maestro flows can drive the whole flow on an
 * emulator (which can't see real mDNS). Release builds contain no loopback.
 *
 * All socket / pairing I/O runs on a single-thread background executor; Compose state is mutated only
 * on the main thread and only for the CURRENT attempt (a monotonic [generation] fences stale
 * callbacks after cancel / timeout / scenario switch). The flow never fakes success: [PairingScreen.PAIRED]
 * is reached only on a real `PINNED` result. [onCleared] shuts the executor, tears down any active
 * dial/harness, and stops discovery so a rotation-recreated VM leaks nothing.
 */
class PairingViewModel(app: Application) : AndroidViewModel(app) {
    var screen by mutableStateOf(PairingScreen.WELCOME)
        private set
    var foundDevices by mutableStateOf<List<FoundDevice>>(emptyList())
        private set
    var sasCode by mutableStateOf<String?>(null)
        private set
    var pairedWith by mutableStateOf<String?>(null)
        private set
    var identityChangedName by mutableStateOf<String?>(null)
        private set

    /**
     * Live post-pairing connection state (A7 "Connected" ⇄ "Paired · offline"). Driven by the
     * [ConnectionCoordinator] for a REAL session; set cosmetically to CONNECTED for the DEBUG loopback
     * pair (which has no live peer to keep a channel with).
     */
    var connectionState by mutableStateOf(ConnectionState.PAIRED_OFFLINE)
        private set

    /** D1: becomes true after [discoveryTimeoutMs] of empty discovery → shows "Can't see your Mac?" */
    var showTroubleshooterEntry by mutableStateOf(false)
        private set

    /** D1: set when the camera grant was denied so A2 falls back here with an inline notice (§7.3). */
    var cameraDeniedNotice by mutableStateOf(false)
        private set

    /** A3: a transient "that's not a Compote code" message for an unreadable / foreign QR (§A3). */
    var qrError by mutableStateOf<String?>(null)
        private set

    /**
     * A8: remembers whether POST_NOTIFICATIONS was ever observed as granted this session, so the hub
     * can tell NOT_YET (never granted) apart from REVOKED (granted, then turned off in Settings) when
     * the row is re-checked on resume. Sticky-true; only the live system state can flip a chip back.
     */
    var notificationsEverGranted by mutableStateOf(false)
        private set

    // ---- Features / Permissions control center (per-capability toggles) -----------------------

    /** Persisted per-capability toggle INTENT (on/off), independent of the OS grant (Task 2 §2). */
    var capabilityIntents by mutableStateOf<Map<ToggleableCapability, Boolean>>(emptyMap())
        private set

    /** LIVE OS-granted capabilities; re-read on ON_RESUME so a revoke flips the row + drops the cap. */
    var capabilityGranted by mutableStateOf<Set<ToggleableCapability>>(emptySet())
        private set

    /** Sticky: capabilities observed granted this process, so a later revoke reads back as REVOKED. */
    var capabilityEverGranted by mutableStateOf<Set<ToggleableCapability>>(emptySet())
        private set

    /** Nav flag: the Features & Permissions screen is showing (Settings / Connected / Mac-triggered). */
    var showFeatures by mutableStateOf(false)
        private set

    /** Nav flag (this task): the on-demand Known Devices list is showing (from Welcome / Connected). */
    var showKnownDevices by mutableStateOf(false)
        private set

    /** A Mac `CapabilityRequest` landed → auto-surface THIS capability's prompt once on the screen. */
    var pendingCapabilityPrompt by mutableStateOf<ToggleableCapability?>(null)
        private set

    private val appCtx = app.applicationContext
    private val io = Executors.newSingleThreadExecutor { r -> Thread(r, "pairing-io").apply { isDaemon = true } }
    private val main = Handler(Looper.getMainLooper())

    // ---- Persistent, production-grade state ---------------------------------------------------

    /** Stable device identity (Android-Keystore-sealed on disk), reused across launches. */
    private val identityStore by lazy { IdentityStore.forApp(appCtx) }
    @Volatile private var cachedIdentity: DeviceIdentity? = null

    /** Persistent TOFU pin store for the REAL pairing path. Lazy so the FileTrustStore's index/pin
     *  disk read is NOT performed on the calling (main) thread at VM construction (P2-5) — its first
     *  touch is the off-main init load below. */
    private val productionStore: FileTrustStore by lazy { FileTrustStore(File(appCtx.filesDir, "trust")) }

    /** Persistent roster: the remembered device's name + id + last-seen (task §2). */
    private val rememberedStore by lazy { RememberedDeviceStore.forApp(appCtx) }

    /** The remembered peer this launch is showing / reconnecting to (null until paired). */
    @Volatile private var rememberedDevice: RememberedDevice? = null

    /** Real LAN discovery; lifecycle-scoped (started per attempt, stopped on tap/cancel/clear). */
    private var nsd: NsdDiscovery? = null

    /**
     * Inbound mutual-TLS listener for the USB-tethering transport. Over USB the phone is the network
     * gateway and the Mac dials IN, so this accepts that dial (PINNED-ONLY — never re-pairs). Armed
     * only while a USB tether is up AND a device is remembered/pinned; torn down otherwise / on Forget.
     * Wi-Fi is unaffected (the phone still dials the Mac there via [PeerDial]).
     */
    @Volatile private var tetherListener: TetherListener? = null

    /** The in-flight REAL dial (SAS or QR); [PeerDial.cancel] tears its socket down. Written on the io
     *  thread, read on main — @Volatile for safe publication (the generation fence covers logic). */
    @Volatile private var dial: PeerDial? = null

    // Injectable timeouts so debug scenarios (and Maestro) don't wait the real 120s / 12s.
    private var pairingTimeoutMs: Long = Pairing.PAIRING_TIMEOUT_MS
    private var discoveryTimeoutMs: Long = DISCOVERY_TIMEOUT_MS_DEFAULT

    // ---- DEBUG-only loopback state ------------------------------------------------------------

    // Written on the io thread, read on main — @Volatile for safe publication.
    @Volatile private var loopback: LoopbackPairing? = null
    @Volatile private var pending: PendingPairing? = null

    // The trust store backing the CURRENT attempt. Real path → productionStore; debug scenarios →
    // a fresh InMemory store (so scenario runs are hermetic and never touch persistent pins). Null
    // until an attempt selects one (P2-5: avoids eagerly constructing productionStore on the calling
    // thread at field-init); [currentStore] resolves null to the production default.
    private var activeStore: TrustStore? = null
    private val currentStore: TrustStore get() = activeStore ?: productionStore
    private var scenarioStore: InMemoryTrustStore = InMemoryTrustStore()
    private var lastPeerDeviceId: String? = null

    /** Display name of the peer the current attempt is pairing with (for A7 / F3 copy). */
    private var currentPeerName: String = "your Mac"

    // Fences stale background callbacks; bumped on every new attempt and on teardown.
    private var generation = 0

    private var pairingWatchdog: Runnable? = null
    private var discoveryWatchdog: Runnable? = null

    // ---- Persistent post-pairing session ------------------------------------------------------

    /** Persists per-capability toggle intent across launches (Task 2 §2). */
    private val capabilityStore by lazy { CapabilityPreferenceStore(appCtx) }

    /** The last enabled set pushed in a `CapabilityUpdate`, so we only re-send on a real change. */
    @Volatile private var lastSentCapabilities: Set<String>? = null

    /**
     * Plugins hosted over the live control channel: battery is a producer (advertises OUTGOING); the
     * capability-request plugin surfaces an inbound Mac `CapabilityRequest` by highlighting the row on
     * the Features screen (§8.4) — it NEVER auto-enables. The router callback hops to main first.
     */
    private val registry = PluginRegistry().apply {
        register(BatteryPlugin)
        register(CapabilityRequestPlugin { id -> onMain { handleCapabilityRequest(id) } })
        // Notifications: owns the notification body cases; an inbound Mac DISMISS routes through the
        // bridge to the listener service's cancelNotification (no VM reference — the service may
        // outlive/precede the Activity). Runs on the reader thread; cancelNotification is thread-safe.
        register(NotificationPlugin { key -> NotificationBridge.dismiss(key) })
        // Clipboard (bidirectional): owns the Clipboard body case; an inbound Mac value routes through
        // the bridge to a best-effort ClipboardManager apply (foreground-gated on Android 10+). Runs on
        // the reader thread; the bridge hops the actual clip work to the main-thread controller state.
        register(ClipboardPlugin { env -> ClipboardBridge.applyInbound(env) })
        // Files (bidirectional): owns the File* body cases; every inbound frame routes to the file
        // controller (via the bridge), which demuxes by transfer_id — a Mac offer starts a gated
        // receive, and accept/chunk/complete/cancel feed a transfer in flight. Runs on the reader thread.
        register(FilePlugin { env -> FileTransferBridge.onInboundFrame(env) })
        // Photos (phone → Mac browse + download): owns the Photo* body cases; every inbound request
        // routes to the photo controller (via the bridge), which answers library/thumbnail requests and
        // serves originals by REUSING the file engine. Gated on `photos` + a live session. Reader thread.
        register(PhotoPlugin { env -> PhotoBridge.onInboundFrame(env) })
        // Contacts (phone → Mac read-only browse + search): owns the Contact* body cases; every inbound
        // request routes to the contacts controller (via the bridge), which answers browse/search + detail
        // requests. Gated on `contacts` + a live session. Read-only — no write path. Reader thread.
        register(ContactsPlugin { env -> ContactsBridge.onInboundFrame(env) })
        // Messages / SMS (phone → Mac mirror + send): registered via the FLAVOR seam so `src/main` never
        // references an SMS class. In the `full` flavor this registers the SmsPlugin (owns the Sms* body
        // cases; inbound requests route to the gated SmsController via the bridge). In the `play` flavor
        // it is a no-op — no SMS plugin, no SMS body cases, capability permanently unavailable (§8.9).
        smsSupport.registerInto(this)
    }

    /**
     * Drives [connectionState] + owns the live [SessionChannel]; never touches the trust store. The
     * callback ALSO keeps the [CompoteConnectionService] foreground service running for the lifetime of a
     * real session (P0-2): it (re)starts it whenever the phone is CONNECTED/CONNECTING so the process
     * survives backgrounding. It never STOPS it here — a stop would demote the process on a transient
     * drop→reconnect and risk it being killed mid-reconnect; stops are issued explicitly at
     * Disconnect / Forget / teardown / a reconnect that finally fails.
     */
    private val coordinator = ConnectionCoordinator { st ->
        onMain {
            connectionState = st
            if (ConnectionServiceController.shouldRun(st, currentAttemptReal)) {
                ConnectionServiceController.ensureRunning(appCtx, connectionServiceDeviceName())
            }
        }
    }

    /** Friendly peer name for the foreground-service notification; never blank (falls back downstream). */
    private fun connectionServiceDeviceName(): String? =
        pairedWith ?: rememberedDevice?.displayName ?: currentPeerName

    /** Stop the session-keepalive foreground service (session ended / no reconnect pending). */
    private fun stopConnectionService() = ConnectionServiceController.stop(appCtx)

    /** Live battery producer for the current session; unregistered on disconnect/drop/onCleared. */
    private var batteryReporter: BatteryReporter? = null

    /** True while the CURRENT attempt is a REAL network dial (vs the DEBUG loopback) — gates the
     *  persistent session + reconnect (loopback has no live peer to keep a channel with). */
    private var currentAttemptReal = false

    /** Suppresses auto-reconnect after a user-initiated Disconnect (stays paired-offline until re-pair). */
    private var userDisconnected = false

    // Last real endpoint, kept for a best-effort liveness reconnect (task §5).
    private var lastHost: String? = null
    private var lastPort: Int = 0

    /** Cached static device metadata (name / maker / model) read once off-main; the Identity proto is
     *  rebuilt per dial so its outgoing_capabilities reflects the CURRENT enabled set (Task 2 §3). */
    @Volatile private var cachedMeta: DeviceMetadata? = null

    private fun metadata(): DeviceMetadata = cachedMeta ?: deviceMetadata(appCtx).also { cachedMeta = it }

    /**
     * The outgoing capability ids advertised at the NEXT handshake: always the pairing control cap +
     * the live enabled set (battery + every toggle that is ON and whose permission is granted). Never
     * advertises an ungranted capability (no over-claim).
     */
    private fun outgoingCapabilityIds(): List<String> =
        (listOf(Capabilities.PAIRING) + enabledCapabilityIds(capabilityIntents, capabilityGranted)).distinct()

    private fun localIdentityProto(): Identity =
        buildLocalIdentity(identity().deviceId, metadata(), outgoing = outgoingCapabilityIds())

    /** Test seam (P2-5): the name of the thread the cold-start disk/IPC load actually ran on. Lets a
     *  unit test prove the load never touched the calling (main) thread. Null until the load runs. */
    @Volatile internal var initLoadThreadName: String? = null

    init {
        // The file-progress listener is pure in-memory wiring — safe on the calling thread.
        FileTransferBridge.setListener { list -> onMain { fileTransfers = list } }

        // P2-5: ALL cold-start disk/IPC — SharedPreferences (toggle intents), the CapabilityGrants IPC
        // (grant state), the roster read, the trust-store pin read, and the identity/Identity-proto warm
        // — runs on the io executor, NEVER the constructing (main) thread, so VM creation can't jank cold
        // start or trip StrictMode. The loaded state + bridge gate seeds + launch routing are applied
        // back on main once ready; the screen stays WELCOME until then, re-routing to KNOWN_DEVICE only
        // when a remembered device is BOTH in the roster AND still pinned (real paired state — a
        // roster-without-pin from an external clear / partial loss / DEBUG-loopback phantom onboards).
        io.execute {
            initLoadThreadName = Thread.currentThread().name
            val intents = runCatching { capabilityStore.loadIntents() }.getOrDefault(emptyMap())
            val granted = runCatching { CapabilityGrants.grantedSet(appCtx) }.getOrDefault(emptySet())
            val remembered = runCatching { rememberedStore.load() }.getOrNull()
            val pinned = remembered != null &&
                runCatching { productionStore.pinned(remembered.deviceId) != null }.getOrElse { false }
            // Warm the identity + populated Identity proto so the first real dial is fast (Keystore +
            // BC key work + Settings/Build metadata read) — also off-main.
            runCatching { localIdentityProto() }
            onMain { applyInitialLoad(intents, granted, remembered, pinned) }
        }
    }

    /** Apply the off-main cold-start load on the main thread: capability state, bridge gate seeds, and
     *  launch routing (see [init]). Loaded toggle intents are MERGED so a user toggle made during the
     *  brief load window is not clobbered (the user's in-memory value wins). */
    private fun applyInitialLoad(
        intents: Map<ToggleableCapability, Boolean>,
        granted: Set<ToggleableCapability>,
        remembered: RememberedDevice?,
        pinned: Boolean,
    ) {
        capabilityIntents = intents + capabilityIntents // user changes during the load window win
        capabilityGranted = granted
        capabilityEverGranted = capabilityEverGranted + granted
        // Seed every bridge's capability gate so the listener service (which may already be running)
        // never mirrors/serves before the toggle+grant say so.
        NotificationBridge.setCapabilityEnabled(notificationsCapabilityEnabled())
        ClipboardBridge.setCapabilityEnabled(clipboardCapabilityEnabled())
        FileTransferBridge.setCapabilityEnabled(filesCapabilityEnabled())
        PhotoBridge.setCapabilityEnabled(photosCapabilityEnabled())
        ContactsBridge.setCapabilityEnabled(contactsCapabilityEnabled())
        smsSupport.setCapabilityEnabled(messagesCapabilityEnabled())

        // Launch routing applies ONLY while the user is still on the initial WELCOME screen: the brief
        // async load can race a fast first tap (Scan QR / Enter code), and re-running launchScreen then
        // would clobber an in-progress pairing back to Welcome/KnownDevice. If they've already navigated,
        // leave the screen (and skip the auto-reconnect) — they're actively pairing.
        if (screen != PairingScreen.WELCOME) return
        rememberedDevice = remembered.takeIf { pinned }
        screen = launchScreen(remembered, pinned)
        if (pinned && remembered != null) {
            pairedWith = remembered.displayName
            currentPeerName = remembered.displayName
            lastPeerDeviceId = remembered.deviceId
            connectionState = ConnectionState.PAIRED_OFFLINE
            startKnownDeviceReconnect()
            // Arm the USB-tether inbound listener if the phone is already tethered at launch.
            refreshUsbListener()
        }
    }

    private fun identity(): DeviceIdentity =
        cachedIdentity ?: identityStore.load().also { cachedIdentity = it }

    /**
     * Test-only seam: pre-seed the phone [DeviceIdentity] so REAL-dial / session unit tests bypass the
     * Android-Keystore-sealed [IdentityStore] (whose AES key generation is unavailable under
     * Robolectric). Because [identity] short-circuits on [cachedIdentity], seeding it means the lazy
     * [identityStore] is never touched. Production NEVER calls this — the real identity is always loaded
     * from disk. Kept `internal` so only same-module tests can reach it.
     */
    internal fun seedIdentityForTest(identity: DeviceIdentity) {
        cachedIdentity = identity
    }

    private fun onMain(block: () -> Unit) = main.post(block)

    private fun onMainIfCurrent(gen: Int, block: () -> Unit) = onMain { if (gen == generation) block() }

    // ---- Entry points (production / happy path) ------------------------------------------------

    /** A1 "Scan QR code" → A2 camera priming (the PRIMARY path, §5.3). */
    fun onScanQr() {
        qrError = null
        cameraDeniedNotice = false
        activeStore = productionStore
        screen = PairingScreen.CAMERA_PRIMING
    }

    /** A2 → OS camera dialog granted → A3 scanner. */
    fun onCameraGranted() {
        qrError = null
        activeStore = productionStore
        screen = PairingScreen.QR_SCANNER
    }

    /**
     * A2 → OS camera dialog denied. NEVER a wall (§7.3): fall through gracefully to the SAS path
     * (D1) with an inline notice, so a camera refusal still pairs — with a code instead.
     */
    fun onCameraDenied() {
        cameraDeniedNotice = true
        onEnterCodeInstead()
    }

    /**
     * SAS path entry. PRODUCTION: real [NsdDiscovery] browse of `_compote._tcp`. DEBUG: the in-process
     * loopback responder so the Maestro SAS flow drives the whole choreography on an emulator.
     */
    fun onEnterCodeInstead() {
        pairingTimeoutMs = Pairing.PAIRING_TIMEOUT_MS
        discoveryTimeoutMs = DISCOVERY_TIMEOUT_MS_DEFAULT
        if (BuildConfig.DEBUG) {
            scenarioStore = InMemoryTrustStore()
            activeStore = scenarioStore
            beginDiscovery(LoopbackOutcome.PIN)
        } else {
            activeStore = productionStore
            beginRealDiscovery()
        }
    }

    // ---- QR path (initiator; PRIMARY per §5.3) -------------------------------------------------

    /**
     * Production QR entry: a decoded `compote://pair?...` URI (from the A3 scanner, or the dev inject
     * feeding the SAME string). Parses it — an unreadable / foreign code sets [qrError] and stays put,
     * never a crash — then dials the encoded endpoint over a REAL TLS socket ([PeerDial.qr]) with the
     * scanned `token` + `fp` on the io thread. The transport verifies the presented leaf's fingerprint
     * against `fp` and pins DIRECTLY on success (A7) with NO digit compare; a mismatch fails closed → FR.
     */
    fun onQrDecoded(uri: String) {
        val parsed = runCatching { QrToken.parse(uri) }.getOrNull()
        if (parsed == null) {
            qrError = "That doesn't look like a Compote code."
            return
        }
        qrError = null
        val store = currentStore
        val real = store === productionStore
        currentAttemptReal = real
        currentPeerName = "your Mac"
        lastPeerDeviceId = parsed.deviceId // pin key for F3 "forget & pair again" on the QR path
        screen = PairingScreen.QR_PAIRING
        armPairingWatchdog(generation)
        val gen = generation
        io.execute {
            try {
                // The QR `ep` host may be a `.local` mDNS name; resolve to a numeric IP FIRST so the
                // raw TLS socket never dials `.local` (unreliable on Android → hang → "code expired").
                val target = resolveQrTarget(parsed.host, parsed.deviceId)
                val name = target.name ?: "your Mac"
                onMainIfCurrent(gen) {
                    currentPeerName = name
                    if (real) { lastHost = target.ip; lastPort = parsed.port }
                }
                val dialer = PeerDial(identity(), store, localIdentityProto())
                dial = dialer
                val toDial = if (target.ip == parsed.host) parsed else parsed.copy(host = target.ip)
                val result = dialer.qr(toDial, keepOpen = real)
                onMainIfCurrent(gen) { resolveResult(result, name) }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) {
                    cancelPairingWatchdog()
                    screen = PairingScreen.FAILED
                }
            }
        }
    }

    /** A dial endpoint: a numeric [ip] to connect to, plus the peer's friendly [name] if we learned it. */
    private data class DialTarget(val ip: String, val name: String?)

    /**
     * Resolves a QR `ep` host to a numeric IP, best-effort, on the current (io) thread:
     *  1. already a numeric literal → use as-is (no lookup);
     *  2. else browse `_compote._tcp` briefly for the peer whose TXT `did` matches [deviceId] and use
     *     its NsdManager-resolved IP (this ALSO yields the Mac's friendly name for A7);
     *  3. else a bounded blocking `InetAddress.getByName` (so a `.local` name that never resolves
     *     FAILS cleanly instead of hanging the dial).
     * Throws [IOException] if none succeed — the caller lands on a clean failure, never a hang.
     */
    private fun resolveQrTarget(host: String, deviceId: String?): DialTarget {
        if (isNumericIp(host)) return DialTarget(host, null)
        resolveViaNsd(deviceId, QR_NSD_RESOLVE_MS)?.let { return DialTarget(it.host, it.name) }
        resolveViaDns(host, QR_DNS_RESOLVE_MS)?.let { return DialTarget(it, null) }
        throw IOException("could not resolve \"$host\" to an IP address")
    }

    /** Browse for the advertised peer with a matching [deviceId]; returns its resolved IP peer, bounded. */
    private fun resolveViaNsd(deviceId: String?, timeoutMs: Long): ResolvedPeer? {
        val d = NsdDiscovery(appCtx)
        val latch = CountDownLatch(1)
        val hit = AtomicReference<ResolvedPeer?>(null)
        d.start { peers ->
            val match = peers.firstOrNull { deviceId != null && it.deviceId == deviceId }
                ?: peers.firstOrNull().takeIf { deviceId == null }
            if (match != null && hit.compareAndSet(null, match)) latch.countDown()
        }
        return try {
            latch.await(timeoutMs, TimeUnit.MILLISECONDS)
            hit.get()
        } finally {
            d.stop()
        }
    }

    /** Bounded blocking name→IP resolve on a throwaway thread; null on timeout/failure (never hangs). */
    private fun resolveViaDns(host: String, timeoutMs: Long): String? {
        val ex = Executors.newSingleThreadExecutor { r ->
            Thread(r, "qr-dns-resolve").apply { isDaemon = true }
        }
        return try {
            val f = ex.submit<String?> {
                runCatching { InetAddress.getByName(host).hostAddress }.getOrNull()
            }
            runCatching { f.get(timeoutMs, TimeUnit.MILLISECONDS) }.getOrNull()
        } finally {
            ex.shutdownNow()
        }
    }

    /**
     * DEBUG only ("pairing scenarios" route): drive the QR path end-to-end without a Mac to scan.
     * Stands up the loopback responder's REAL TLS server, builds a valid `compote://pair?...` from its
     * identity (its leaf → `fp`, a fresh token its `TokenPolicy` accepts, the bound loopback endpoint),
     * and feeds it to [onQrDecoded] — so the SAME real parse→[PeerDial.qr] dial a live scan uses runs
     * against the loopback server over a real socket. [mismatch] encodes a WRONG `fp` so the transport
     * fails closed (`FINGERPRINT_MISMATCH`) and pins nothing.
     */
    fun startQrScenario(mismatch: Boolean) {
        if (!BuildConfig.DEBUG) return
        resetForNewAttempt()
        pairingTimeoutMs = Pairing.PAIRING_TIMEOUT_MS
        scenarioStore = InMemoryTrustStore()
        activeStore = scenarioStore
        screen = PairingScreen.QR_PAIRING

        val gen = generation
        val outcome = if (mismatch) LoopbackOutcome.QR_FINGERPRINT_MISMATCH else LoopbackOutcome.QR_PIN
        val harness = LoopbackPairing(outcome = outcome, initiatorStore = scenarioStore)
        loopback = harness
        lastPeerDeviceId = harness.peerDeviceId
        io.execute {
            try {
                harness.startResponder()
                val uri = harness.qrUri()
                // Hand the built URI to the production decode path — camera bitmap decode bypassed.
                onMainIfCurrent(gen) { onQrDecoded(uri) }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) { screen = PairingScreen.FAILED }
            }
        }
    }

    // ---- Debug scenario affordance -------------------------------------------------------------

    fun onOpenScenarios() { if (BuildConfig.DEBUG) screen = PairingScreen.DEV_SCENARIOS }

    /**
     * DEBUG only (reached from the "pairing scenarios" route): drive a specific failure/recovery
     * path against the loopback responder. Uses short injected timeouts so the TIMEOUT / NO_PEER
     * rungs are fast enough for on-device Maestro.
     */
    fun startScenario(outcome: LoopbackOutcome) {
        if (!BuildConfig.DEBUG) return
        pairingTimeoutMs = if (outcome == LoopbackOutcome.TIMEOUT) 3_000L else Pairing.PAIRING_TIMEOUT_MS
        discoveryTimeoutMs = if (outcome == LoopbackOutcome.NO_PEER) 2_000L else DISCOVERY_TIMEOUT_MS_DEFAULT
        scenarioStore = InMemoryTrustStore()
        activeStore = scenarioStore
        beginDiscovery(outcome)
    }

    // ---- Discovery -----------------------------------------------------------------------------

    /**
     * PRODUCTION discovery: browse `_compote._tcp` via [NsdDiscovery]; each resolved peer becomes a
     * tappable D1 row carrying its dialable `host:port`. The browse is stopped on tap / cancel / clear.
     */
    private fun beginRealDiscovery() {
        resetForNewAttempt()
        screen = PairingScreen.DISCOVERING
        armDiscoveryWatchdog(generation)
        val gen = generation
        val d = NsdDiscovery(appCtx)
        nsd = d
        d.start { peers ->
            onMainIfCurrent(gen) {
                foundDevices = peers.map {
                    FoundDevice(it.name, "on this network", it.host, it.port, it.deviceId)
                }
            }
        }
    }

    /** DEBUG discovery: the in-process loopback responder appears as the single tappable D1 row. */
    private fun beginDiscovery(outcome: LoopbackOutcome) {
        resetForNewAttempt()
        screen = PairingScreen.DISCOVERING
        armDiscoveryWatchdog(generation)
        val gen = generation

        if (outcome == LoopbackOutcome.NO_PEER) {
            // Never start a responder → discovery stays empty → troubleshooter (T).
            return
        }

        val harness = LoopbackPairing(outcome = outcome, initiatorStore = scenarioStore)
        loopback = harness
        lastPeerDeviceId = harness.peerDeviceId
        currentPeerName = harness.macName
        io.execute {
            try {
                harness.startResponder()
                onMainIfCurrent(gen) { foundDevices = listOf(FoundDevice(harness.macName, "on this network")) }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) { screen = PairingScreen.FAILED }
            }
        }
    }

    /** D1 row tap. A real peer ([FoundDevice.host] set) dials over TLS; the loopback row (DEBUG) dials
     *  the in-process responder. */
    fun onDeviceTapped(device: FoundDevice? = null) {
        val loop = loopback
        if (BuildConfig.DEBUG && loop != null && device?.host == null) {
            dialLoopback(loop)
            return
        }
        val host = device?.host ?: return
        currentPeerName = device.name
        lastPeerDeviceId = device.deviceId // stable pin key for F3 "forget & pair again"
        dialSasReal(host, device.port, device.name)
    }

    /** Manual "Add by address" (troubleshooter, §5.2) — the always-available real dial path. */
    fun onConnectByAddress(input: String) {
        val ep = parseManualEndpoint(input) ?: return
        val host = ep.host ?: return
        activeStore = productionStore
        // A manual dial has no discovery step, so drive straight to the pairing choreography.
        resetForNewAttempt()
        currentPeerName = ep.name
        dialSasReal(host, ep.port, ep.name)
    }

    /** SAS initiator over a REAL TLS socket to [host]:[port]. */
    private fun dialSasReal(host: String, port: Int, name: String) {
        stopNsd()
        cancelDiscoveryWatchdog()
        armPairingWatchdog(generation)
        currentAttemptReal = true
        lastHost = host
        lastPort = port
        val gen = generation
        val store = productionStore
        io.execute {
            try {
                val dialer = PeerDial(identity(), store, localIdentityProto())
                dial = dialer
                when (val oc = dialer.sas(host, port)) {
                    is ConnectOutcome.NeedsConfirm -> {
                        pending = oc.pending
                        onMainIfCurrent(gen) {
                            sasCode = oc.pending.sasCode
                            screen = PairingScreen.SAS_CONFIRM
                        }
                    }
                    is ConnectOutcome.Resolved ->
                        onMainIfCurrent(gen) { resolveResult(oc.result, name) }
                }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) {
                    cancelPairingWatchdog()
                    screen = PairingScreen.FAILED
                }
            }
        }
    }

    /** DEBUG: dial the in-process loopback responder (Maestro SAS flow). */
    private fun dialLoopback(harness: LoopbackPairing) {
        cancelDiscoveryWatchdog()
        armPairingWatchdog(generation)
        currentAttemptReal = false
        val gen = generation
        io.execute {
            try {
                when (val oc = harness.connectInitiator()) {
                    is ConnectOutcome.NeedsConfirm -> {
                        pending = oc.pending
                        onMainIfCurrent(gen) {
                            sasCode = oc.pending.sasCode
                            screen = PairingScreen.SAS_CONFIRM
                        }
                    }
                    is ConnectOutcome.Resolved ->
                        onMainIfCurrent(gen) { resolveResult(oc.result, harness.macName) }
                }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) {
                    cancelPairingWatchdog()
                    screen = PairingScreen.FAILED
                }
            }
        }
    }

    // ---- SAS decision --------------------------------------------------------------------------

    fun onConfirm() {
        val p = pending ?: return
        val name = currentPeerName
        screen = PairingScreen.WAITING
        val gen = generation
        io.execute {
            try {
                val result = p.confirm()
                onMainIfCurrent(gen) { resolveResult(result, name) }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) {
                    cancelPairingWatchdog()
                    screen = PairingScreen.FAILED
                }
            }
        }
    }

    /** User rejected on S1 → FR. Send the reject THEN tear down on the io thread (serialized). */
    fun onReject() {
        cancelPairingWatchdog()
        val p = pending
        val h = loopback
        val d = dial
        loopback = null
        dial = null
        pending = null
        generation++
        sasCode = null
        screen = PairingScreen.FAILED_MISMATCH
        io.execute {
            runCatching { p?.reject() } // write reject before closing the socket underneath it
            runCatching { h?.close() }
            runCatching { d?.cancel() }
        }
    }

    /** Terminal mapping for a completed result. Only PINNED keeps the peer through to A7. */
    private fun resolveResult(result: PairingResult, name: String) {
        cancelPairingWatchdog()
        // The pin is stored under the id the peer presented, so remember / Forget must use that one: a
        // manual address has no id up front, and an advertised one is only a hint.
        if (currentAttemptReal) dial?.peerIdentity?.deviceId?.let { lastPeerDeviceId = it }
        when (val target = screenForResult(result)) {
            PairingScreen.PAIRED -> {
                pairedWith = name
                screen = PairingScreen.PAIRED
                // Remember it (incl. the address we just dialed) for the next launch's direct-dial.
                lastPeerDeviceId?.let { rememberConnected(it, name, lastHost, lastPort) }
                if (currentAttemptReal) {
                    startSession(name)
                } else {
                    // DEBUG loopback: no live peer to keep a channel with — show Connected cosmetically.
                    connectionState = ConnectionState.CONNECTED
                    teardownActivePeer()
                }
            }
            PairingScreen.FAILED_IDENTITY -> {
                identityChangedName = name
                screen = PairingScreen.FAILED_IDENTITY
                teardownActivePeer() // no pin written; only "Forget" mutates the store (removes).
            }
            else -> {
                screen = target
                teardownActivePeer()
            }
        }
    }

    // ---- Recovery actions ----------------------------------------------------------------------

    /**
     * F3 recovery. Clears the stale pin from the trust store (the ONLY store mutation in the whole
     * flow, and it only REMOVES), then restarts pairing — DEBUG reuses the loopback against the same
     * store, PRODUCTION re-runs real discovery so the fresh cert evaluates UNKNOWN → pairs → re-pins.
     */
    fun onForgetAndPairAgain() {
        lastPeerDeviceId?.let { currentStore.unpin(it) }
        identityChangedName = null
        pairingTimeoutMs = Pairing.PAIRING_TIMEOUT_MS
        discoveryTimeoutMs = DISCOVERY_TIMEOUT_MS_DEFAULT
        if (BuildConfig.DEBUG && activeStore === scenarioStore) {
            beginDiscovery(LoopbackOutcome.PIN) // reuses scenarioStore (now unpinned)
        } else {
            beginRealDiscovery()
        }
    }

    fun onOpenTroubleshooter() { screen = PairingScreen.TROUBLESHOOTER }

    /** Troubleshooter retry → re-run discovery. */
    fun onTroubleshooterRetry() = onEnterCodeInstead()

    // ---- Cancels / navigation ------------------------------------------------------------------

    /** Cancel from D1 / S2 / QR scanner / troubleshooter: drops the peer, ending any in-flight work. */
    fun onBackToWelcome() {
        cancelPairingWatchdog()
        cancelDiscoveryWatchdog()
        stopNsd()
        dropActivePeer()
        generation++
        resetStateToWelcome()
    }

    /**
     * Forget the current peer and close its sockets on a SEPARATE thread: the io thread may be blocked
     * on them (a dial, or [onConfirm] waiting up to two minutes for the Mac's answer), and closing them
     * is what unblocks it.
     */
    private fun dropActivePeer() {
        val h = loopback
        val d = dial
        loopback = null
        dial = null
        pending = null
        if (h == null && d == null) return
        thread(name = "pairing-teardown", isDaemon = true) {
            runCatching { h?.close() }
            runCatching { d?.cancel() }
        }
    }

    /** A7 "Continue" → A8 permission hub (the landing target after pairing, §7.3/§7.4). */
    fun onContinueFromPaired() { screen = PairingScreen.PERMISSION_HUB }

    /**
     * A8 records a POST_NOTIFICATIONS grant result. Sticky-true: once granted, a later revoke in
     * system settings is what the ON_RESUME re-check reads back as REVOKED (via [notificationStatus]).
     */
    fun noteNotificationsGranted(granted: Boolean) {
        if (granted) notificationsEverGranted = true
    }

    /** A8 "Done for now" — the hub is skippable, never a gate (§7.3). Dismisses to the start. */
    fun onDonePermissionHub() = onBackToWelcome()

    fun onRetryFromFailed() = onBackToWelcome()

    fun onOpenSelfTest() { if (BuildConfig.DEBUG) screen = PairingScreen.SELF_TEST }

    private fun resetStateToWelcome() {
        sasCode = null
        pairedWith = null
        identityChangedName = null
        foundDevices = emptyList()
        showTroubleshooterEntry = false
        cameraDeniedNotice = false
        qrError = null
        screen = PairingScreen.WELCOME
    }

    /** Fence stale callbacks + tear down any prior peer/discovery off the main thread, then clear D1. */
    private fun resetForNewAttempt() {
        cancelPairingWatchdog()
        cancelDiscoveryWatchdog()
        stopNsd()
        teardownSession() // a new pairing attempt ends any prior live session (stays paired)
        userDisconnected = false
        dropActivePeer()
        generation++
        sasCode = null
        pairedWith = null
        foundDevices = emptyList()
        showTroubleshooterEntry = false
        qrError = null
    }

    private fun teardownActivePeer() {
        val h = loopback
        val d = dial
        loopback = null
        dial = null
        pending = null
        io.execute {
            runCatching { h?.close() }
            runCatching { d?.cancel() }
        }
    }

    private fun stopNsd() {
        val d = nsd
        nsd = null
        d?.stop()
    }

    // ---- Persistent session (post-pair control channel) ---------------------------------------

    /**
     * A real pair completed: KEEP the socket open and run a persistent session over it. Detaches the
     * live socket from the [dial] (so it survives the dialer's teardown), builds a [SessionChannel]
     * off-main, moves [connectionState] → CONNECTED, and — iff the peer negotiated
     * [Capabilities.BATTERY] — starts the [BatteryReporter].
     */
    private fun startSession(name: String) {
        userDisconnected = false
        val dialer = dial ?: run { connectionState = ConnectionState.PAIRED_OFFLINE; return }
        val negotiated = dialer.negotiated ?: emptySet()
        val peerId = lastPeerDeviceId ?: dialer.peerIdentity?.deviceId ?: "peer"
        val socket = dialer.detachSocket()
        dial = null
        if (socket == null) { coordinator.onDrop(); return }
        buildSession(socket, negotiated, peerId, generation, lastHost, lastPort)
    }

    /**
     * Builds + starts a [SessionChannel] over [socket] off-main, then wires state/battery on main —
     * but ONLY if the attempt is still current. [gen] is captured on the calling (main) thread; before
     * adopting the channel the main-thread hop re-checks [userDisconnected] AND the generation fence,
     * so a Disconnect (or a new attempt) that raced a drop-triggered reconnect is not silently
     * reverted: a stale session is torn down (socket closed, no battery receiver registered) instead.
     */
    private fun buildSession(
        socket: SSLSocket,
        negotiated: Set<String>,
        peerId: String,
        gen: Int,
        host: String? = null,
        port: Int = 0,
    ) {
        if (io.isShutdown) { // a reconnect that finished after onCleared
            runCatching { socket.close() }
            return
        }
        io.execute {
            lateinit var channel: SessionChannel
            try {
                channel = SessionChannel(
                    input = socket.inputStream,
                    output = socket.outputStream,
                    negotiated = negotiated,
                    registry = registry,
                    peerDeviceId = peerId,
                    onClose = { runCatching { socket.close() } },
                    onDropped = { onMain { onSessionDropped(channel) } },
                )
            } catch (t: Throwable) {
                runCatching { socket.close() }
                onMain { if (!userDisconnected && gen == generation) coordinator.onDrop() }
                return@execute
            }
            channel.start()
            onMain {
                if (sessionIsStale(userDisconnected, gen, generation)) {
                    channel.close() // disconnect / new attempt raced this reconnect — no revert, no leak
                } else if (!channel.isOpen) {
                    endDroppedSession() // it died before we got here: never show it as connected
                } else {
                    coordinator.connected(channel)
                    // Single choke point where a session becomes live (task §2): record the address we
                    // just connected to so the next launch can direct-dial it (self-heals on IP change).
                    // A null host (USB-tether adopt) preserves the stored Wi-Fi address rather than it.
                    if (host != null) {
                        rememberConnected(peerId, rememberedDevice?.displayName ?: pairedWith ?: currentPeerName, host, port)
                    }
                    if (Capabilities.BATTERY in negotiated) startBattery(channel)
                    // Adopt this channel as the notification mirror sink (subject to the bridge's
                    // capability+access gate); the listener service pushes through it.
                    NotificationBridge.setSession { env -> channel.send(env) }
                    // Adopt this channel for outbound clipboard (subject to the bridge's capability +
                    // foreground gate); inbound Mac clipboard also applies best-effort through it.
                    ClipboardBridge.setSession { env -> channel.send(env) }
                    // Adopt this channel for file transfer (subject to the bridge's capability gate);
                    // inbound Mac offers + in-flight transfer frames route through it.
                    FileTransferBridge.setSession(channel::sendFileFrame)
                    // Photos share the same session: library/thumbnail replies + served originals ride it.
                    PhotoBridge.setSession { env -> channel.send(env) }
                    // Contacts share the same session: browse/search + detail replies ride it, gated on `contacts`.
                    ContactsBridge.setSession { env -> channel.send(env) }
                    // Messages / SMS share the same session (flavor seam; no-op in `play`): conversation/
                    // thread replies, send results, and live SmsIncoming pushes ride it — gated on `messages`.
                    smsSupport.setSession { env -> channel.send(env) }
                    // Announce the live enabled set once on connect (§8.3), then again on every change.
                    lastSentCapabilities = null
                    sendCapabilityUpdate(channel)
                }
            }
        }
    }

    private fun startBattery(channel: SessionChannel) {
        stopBattery()
        val reporter = BatteryReporter(appCtx, sink = { env -> channel.send(env) })
        batteryReporter = reporter
        reporter.start()
    }

    private fun stopBattery() {
        batteryReporter?.stop()
        batteryReporter = null
    }

    /**
     * A7 Disconnect (task §4): cleanly end the live session (close the channel, stop battery reports)
     * but STAY paired — the pin is untouched (only Forget/unpair removes it). Local state →
     * paired-offline; auto-reconnect is suppressed until the next pair.
     */
    fun onDisconnect() {
        userDisconnected = true
        generation++ // fence any in-flight reconnect: its buildSession main-hop will see a stale gen
        val inflight = dial
        dial = null
        stopBattery()
        NotificationBridge.setSession(null)
        ClipboardBridge.setSession(null)
        FileTransferBridge.setSession(null)
        PhotoBridge.setSession(null)
        ContactsBridge.setSession(null)
        smsSupport.setSession(null)
        coordinator.disconnect()
        stopConnectionService() // user ended the session → drop the foreground keepalive
        stopTetherListener() // Fix 2: honor the "armed only while !userDisconnected" contract
        connectionState = ConnectionState.PAIRED_OFFLINE // also covers the DEBUG cosmetic-Connected case
        // Unblock a reconnect currently parked in dialer.reconnect(...) — close its socket from a
        // SEPARATE thread (the io thread may be blocked IN that dial, so a queued io task wouldn't run).
        if (inflight != null) {
            thread(name = "disconnect-cancel", isDaemon = true) { runCatching { inflight.cancel() } }
        }
    }

    /** Liveness (task §5): the session dropped (socket EOF/error) → paired-offline, then try once to
     *  reconnect if the peer is reachable again. Stays paired throughout. Ignored for a [channel] that
     *  is no longer the live one, so a late report cannot take down the session that replaced it. */
    private fun onSessionDropped(channel: SessionChannel) {
        if (coordinator.channel === channel) endDroppedSession()
    }

    private fun endDroppedSession() {
        stopBattery()
        NotificationBridge.setSession(null) // no channel to mirror through until the reconnect adopts one
        ClipboardBridge.setSession(null)
        FileTransferBridge.setSession(null)
        PhotoBridge.setSession(null)
        ContactsBridge.setSession(null)
        smsSupport.setSession(null)
        coordinator.onDrop()
        // Keep the foreground keepalive up across a scheduled reconnect (so the process isn't demoted
        // mid-reconnect); stop it only if no reconnect will be attempted (session truly ended).
        if (!attemptReconnect()) stopConnectionService()
    }

    /**
     * Best-effort single reconnect to the last real endpoint. Only re-establishes a TRUSTED peer
     * ([PeerDial.reconnect] never re-pairs); a failure just stays paired-offline (no retry storm).
     * Returns true iff a reconnect was actually scheduled (so a drop handler knows whether the session
     * is still trying and the foreground keepalive must stay up).
     */
    private fun attemptReconnect(): Boolean {
        if (userDisconnected || !currentAttemptReal) return false
        val host = lastHost ?: return false
        val port = lastPort.takeIf { it > 0 } ?: return false
        val devId = lastPeerDeviceId ?: return false
        coordinator.connecting()
        val gen = generation
        main.postDelayed({
            if (gen != generation || userDisconnected) return@postDelayed
            io.execute {
                val dialer = PeerDial(identity(), productionStore, localIdentityProto())
                dial = dialer
                val socket = runCatching { dialer.reconnect(host, port, devId) }.getOrNull()
                if (socket == null) {
                    dial = null
                    onMain {
                        if (!userDisconnected && gen == generation) {
                            coordinator.onDrop()
                            stopConnectionService() // reconnect failed for good → drop the keepalive
                        }
                    }
                    return@execute
                }
                val negotiated = dialer.negotiated ?: emptySet()
                dial = null
                buildSession(socket, negotiated, devId, gen, host, port)
            }
        }, RECONNECT_DELAY_MS)
        return true
    }

    private fun teardownSession() {
        stopBattery()
        NotificationBridge.setSession(null) // stop mirroring; the listener service leaks nothing
        ClipboardBridge.setSession(null)
        FileTransferBridge.setSession(null)
        PhotoBridge.setSession(null)
        ContactsBridge.setSession(null)
        smsSupport.setSession(null)
        coordinator.disconnect()
        stopConnectionService() // new pairing attempt / VM teardown ends any prior session
    }

    // ---- Remembered device: persistence + relaunch reconnect + Forget --------------------------

    /**
     * Writes/updates the roster off-main so the next launch shows this device immediately AND can
     * direct-dial it (task §2). Records the [host]:[port] we just connected to via
     * [rememberedAfterConnect] (a blank host preserves any prior stored address, e.g. a USB adopt).
     */
    private fun rememberConnected(deviceId: String, name: String, host: String?, port: Int) {
        val d = rememberedAfterConnect(rememberedDevice, deviceId, name, host, port, System.currentTimeMillis())
        rememberedDevice = d
        io.execute { runCatching { rememberedStore.save(d) } }
    }

    /**
     * Re-dials an ALREADY-PINNED peer at [host]:[port] and, iff the transport evaluates it TRUSTED
     * ([PeerDial.reconnect]'s `.ready` fast path — it NEVER re-pairs / TOFUs), hands back the live
     * socket + negotiated caps; null on any failure OR an unknown/changed identity (so a stored IP
     * that now answers with a different cert is rejected, exactly like discovery). [connectTimeoutMs]
     * is short for the stored-address fast path, default for the discovery fallback. Publishes [dial]
     * so an in-flight Disconnect/Forget can cancel the blocking dial from another thread.
     */
    private fun dialReconnect(host: String, port: Int, deviceId: String, connectTimeoutMs: Int): Pair<SSLSocket, Set<String>>? {
        val dialer = PeerDial(identity(), productionStore, localIdentityProto(), connectTimeoutMs = connectTimeoutMs)
        dial = dialer
        val socket = runCatching { dialer.reconnect(host, port, deviceId) }.getOrNull()
        if (socket == null) { dial = null; return null }
        val negotiated = dialer.negotiated ?: emptySet()
        dial = null
        return socket to negotiated
    }

    /**
     * Relaunch / manual **Reconnect** (task §1/§3). We know the peer's [RememberedDevice.deviceId] +
     * its pin. FAST PATH: if we persisted the peer's last-known address, DIRECT-DIAL it first (short
     * connect timeout, pinned-only via [dialReconnect]) — so a network that blocks mDNS multicast
     * (6GHz/WPA3, where discovery resolves NOTHING) still reconnects. FALLBACK: mDNS-discover the peer
     * with the matching `did` (bounded by [KNOWN_DEVICE_DISCOVERY_MS]) and dial its resolved IP — this
     * also picks up an IP change (the direct dial to the stale IP fails fast, discovery finds the new
     * one, and the adopt then RE-persists the new address: self-healing). Both dials are pinned-only:
     * [PeerDial.reconnect] adopts ONLY a `.ready`/TRUSTED peer, so a stored IP now answering with an
     * unknown/changed cert is rejected (never re-pairs). Adopted → CONNECTED; neither path connects →
     * PAIRED_OFFLINE. Off-main; a [generation] fence + [userDisconnected] guard drop stale callbacks;
     * [buildSession]'s adopt is idempotent-guarded so the two paths never double-adopt.
     */
    fun startKnownDeviceReconnect() {
        val remembered = rememberedDevice ?: return
        userDisconnected = false
        currentAttemptReal = true
        refreshUsbListener() // arm the USB inbound path too, in case the Mac dials us over the tether
        coordinator.connecting() // → CONNECTING ("Reconnecting")
        val gen = generation
        io.execute {
            val result = resolveReconnect<Pair<SSLSocket, Set<String>>>(
                remembered,
                directDial = { h, p, id -> dialReconnect(h, p, id, DIRECT_RECONNECT_CONNECT_TIMEOUT_MS) },
                discover = { id -> resolveViaNsd(id, KNOWN_DEVICE_DISCOVERY_MS)?.let { it.host to it.port } },
                discoveredDial = { h, p, id -> dialReconnect(h, p, id, PeerDial.CONNECT_TIMEOUT_MS) },
            )
            when (result) {
                is ReconnectResult.Adopted -> {
                    val (socket, negotiated) = result.session
                    onMainIfCurrent(gen) { lastHost = result.host; lastPort = result.port }
                    buildSession(socket, negotiated, remembered.deviceId, gen, result.host, result.port)
                }
                ReconnectResult.Offline ->
                    onMainIfCurrent(gen) {
                        if (!userDisconnected && gen == generation) {
                            coordinator.onDrop()
                            stopConnectionService() // known-device reconnect found nothing → no keepalive
                        }
                    }
            }
        }
    }

    // ---- USB-tethering transport (docs/superpowers/plans/2026-07-30-usb-tethering.md) ----------

    /**
     * Re-evaluates the USB-tethering state and arms/disarms the inbound [TetherListener] accordingly.
     * Called on launch (when a device is remembered), on manual Reconnect, and from the "Connect over
     * USB" affordance's ON_RESUME (so toggling tethering in Settings and returning takes effect). The
     * listener is armed ONLY when a USB tether is up AND a device is pinned/remembered AND the user
     * hasn't Disconnected — confining the inbound surface. Runs off-main (interface scan + Keystore).
     */
    fun refreshUsbListener() {
        runCatching {
            io.execute {
                // The tether IP doubles as the arm signal AND the bind address (Fix 1(a)): present → a
                // USB tether is up; null → not tethered, so tear any listener down. This is also the
                // teardown for a tether-down (Fix 3): each refresh re-evaluates, and with no tether IP a
                // re-arm has nothing to bind — no bound socket outlives a detected unplug. Kept simple (a
                // ConnectivityManager callback was not added); the launch / Reconnect / affordance
                // ON_RESUME refreshes drive re-evaluation.
                val tetherIp = runCatching { tetherIp(scanInterfaces()) }.getOrNull()
                if (tetherIp != null && rememberedDevice != null && !userDisconnected) {
                    runCatching { startTetherListener(tetherIp) }
                } else {
                    stopTetherListener()
                }
            }
        }
    }

    @Synchronized
    private fun startTetherListener(tetherIp: String) {
        if (tetherListener?.isRunning == true) return
        stopTetherListener() // clear any dead reference before re-arming
        // Bind ONLY to the tether IP (Fix 1(a)) — unreachable from Wi-Fi; adopts pinned peers only.
        val listener = TetherListener(
            identity(), productionStore, localIdentityProto(), bindAddress = tetherIp,
        ) { socket, session ->
            adoptTetherSocket(socket, session)
        }
        tetherListener = listener
        listener.start()
    }

    @Synchronized
    private fun stopTetherListener() {
        tetherListener?.let { runCatching { it.close() } }
        tetherListener = null
    }

    /**
     * A pinned Mac dialed IN over the USB link and resolved [Established.Ready]. Adopt it as the live
     * session — REUSING the exact same [buildSession] path as a Wi-Fi reconnect (identical channel,
     * plugins, capability announce), so USB is transport-only. Skipped (socket closed) if the user has
     * Disconnected or a session is already live, so a redundant inbound dial never double-adopts.
     */
    private fun adoptTetherSocket(socket: SSLSocket, session: Session) {
        onMain {
            // P2-10: reject when there is a live OR pending session (CONNECTED *or* CONNECTING), not
            // only CONNECTED — otherwise a mid-flight Wi-Fi reconnect (CONNECTING) and this USB dial
            // could both buildSession → coordinator.connected twice. Then claim the pending slot
            // synchronously (→ CONNECTING) so a second concurrent inbound dial is fenced out too.
            if (!shouldAdoptInbound(userDisconnected, coordinator.state)) {
                runCatching { socket.close() }
                return@onMain
            }
            currentAttemptReal = true
            coordinator.connecting()
            buildSession(socket, session.negotiated, session.peer.deviceId, generation)
        }
    }

    /**
     * **Reconnect** affordance (task §3), shown while the known device is offline. Re-runs the
     * discover-then-`.ready`-dial reconnect against the remembered peer (never re-pairs). If no device
     * is remembered (defensive), falls back to the last-endpoint liveness reconnect.
     */
    fun onReconnect() {
        if (rememberedDevice != null) startKnownDeviceReconnect() else attemptReconnect()
    }

    /**
     * **Forget this device** (task §3): unpins the peer from the trust store AND clears the roster,
     * then returns to onboarding — the ONLY steady-state action that removes trust. Distinct from
     * [onDisconnect] (which keeps the pin). Fences any in-flight reconnect and tears its socket down
     * from a SEPARATE thread (the io thread may be parked inside a blocking dial), so a stalled
     * reconnect can't revert the forgotten state or leak.
     */
    fun onForget() {
        val devId = lastPeerDeviceId
        userDisconnected = true
        generation++ // fence any in-flight reconnect's main-thread hop
        stopBattery()
        NotificationBridge.setSession(null)
        ClipboardBridge.setSession(null)
        FileTransferBridge.setSession(null)
        FileTransferBridge.purgePartials() // SF-1: resume across a re-pair is impossible — purge staged `.part`s
        PhotoBridge.setSession(null)
        ContactsBridge.setSession(null)
        smsSupport.setSession(null)
        coordinator.disconnect()
        stopConnectionService() // Forget ends the session → drop the foreground keepalive
        stopNsd()
        stopTetherListener() // no pinned peer left → stop accepting inbound USB dials
        rememberedDevice = null
        val inflight = dial
        dial = null
        resetStateToWelcome()
        thread(name = "forget", isDaemon = true) {
            runCatching { inflight?.cancel() }
            // Unpin the PERSISTENT store explicitly: a remembered device's pin only ever lives in the
            // productionStore, so Forget removes it there (not the transient scenario store).
            devId?.let { runCatching { productionStore.unpin(it) } }
            runCatching { rememberedStore.clear() }
        }
    }

    // ---- Features / Permissions control center -------------------------------------------------

    /**
     * Turn a capability ON/OFF (Task 2 §2). Persists the intent, then recomputes the enabled set and
     * pushes a live `CapabilityUpdate` if connected. Turning ON does NOT grant anything here — the
     * screen requests the OS permission; the capability only becomes enabled once granted (gated by
     * [enabledCapabilityIds]). Turning OFF drops it immediately (and re-advertises the smaller set).
     */
    fun setCapabilityIntent(cap: ToggleableCapability, on: Boolean) {
        capabilityIntents = capabilityIntents + (cap to on)
        io.execute { runCatching { capabilityStore.setIntent(cap, on) } }
        onCapabilityStateChanged()
    }

    /**
     * Re-read the LIVE OS grant state (called on the Features screen's ON_RESUME). A revoke made in
     * system settings drops the capability from the enabled set + flips its row to REVOKED; a grant
     * completes a pending toggle. Re-advertises via `CapabilityUpdate` iff the enabled set changed.
     */
    fun onCapabilitiesResumed() {
        val granted = runCatching { CapabilityGrants.grantedSet(appCtx) }.getOrDefault(emptySet())
        capabilityGranted = granted
        capabilityEverGranted = capabilityEverGranted + granted
        onCapabilityStateChanged()
    }

    private fun onCapabilityStateChanged() {
        // The outgoing Identity is rebuilt per dial from the current enabled set, so nothing to cache;
        // just push a live update to any current session.
        NotificationBridge.setCapabilityEnabled(notificationsCapabilityEnabled())
        ClipboardBridge.setCapabilityEnabled(clipboardCapabilityEnabled())
        FileTransferBridge.setCapabilityEnabled(filesCapabilityEnabled())
        PhotoBridge.setCapabilityEnabled(photosCapabilityEnabled())
        ContactsBridge.setCapabilityEnabled(contactsCapabilityEnabled())
        smsSupport.setCapabilityEnabled(messagesCapabilityEnabled())
        sendCapabilityUpdate(coordinator.channel)
    }

    /** True iff the `notifications` capability is currently enabled (toggle on AND access granted). */
    private fun notificationsCapabilityEnabled(): Boolean =
        ToggleableCapability.NOTIFICATIONS.id in enabledCapabilityIds(capabilityIntents, capabilityGranted)

    /** True iff the `clipboard` capability is currently enabled (toggle on — no OS permission gates it). */
    private fun clipboardCapabilityEnabled(): Boolean =
        ToggleableCapability.CLIPBOARD.id in enabledCapabilityIds(capabilityIntents, capabilityGranted)

    /** True iff the `files` capability is currently enabled (toggle on AND storage permission granted). */
    private fun filesCapabilityEnabled(): Boolean =
        ToggleableCapability.FILES.id in enabledCapabilityIds(capabilityIntents, capabilityGranted)

    /** True iff the `photos` capability is currently enabled (toggle on AND READ_MEDIA_* granted). */
    private fun photosCapabilityEnabled(): Boolean =
        ToggleableCapability.PHOTOS.id in enabledCapabilityIds(capabilityIntents, capabilityGranted)

    /** True iff the `contacts` capability is currently enabled (toggle on AND READ_CONTACTS granted). */
    private fun contactsCapabilityEnabled(): Boolean =
        ToggleableCapability.CONTACTS.id in enabledCapabilityIds(capabilityIntents, capabilityGranted)

    /** True iff the `messages` capability is currently enabled (toggle on AND READ_SMS/RECEIVE_SMS
     *  granted). Always false in the `play` flavor (the toggle is never granted there / hidden). */
    private fun messagesCapabilityEnabled(): Boolean =
        ToggleableCapability.MESSAGES.id in enabledCapabilityIds(capabilityIntents, capabilityGranted)

    /**
     * Drives the "Send clipboard to Mac" action's visibility (Task 3): the manual path is offered only
     * while the link is live AND the `clipboard` capability is on. Reads the observable connection +
     * capability state, so Compose recomposes when either flips.
     */
    val clipboardShareAvailable: Boolean
        get() = connectionState == ConnectionState.CONNECTED && clipboardCapabilityEnabled()

    /** UI "Send clipboard to Mac": ship the current clip through the bridge (best-effort, foreground). */
    fun sendClipboardToMac() = ClipboardBridge.sendCurrentClipboard()

    // ---- Files -------------------------------------------------------------------------------

    /** Live snapshot of file transfers (incoming + outgoing) for the Connected screen's progress list. */
    var fileTransfers by mutableStateOf<List<FileTransferInfo>>(emptyList())
        private set

    /** Drives the "Send file to Mac" picker's visibility: the link is live AND `files` is enabled. */
    val filesShareAvailable: Boolean
        get() = connectionState == ConnectionState.CONNECTED && filesCapabilityEnabled()

    /** UI (picker / share target): offer + stream the picked content URI to the Mac (off-main). */
    fun sendFileToMac(uri: Uri) = FileTransferBridge.sendFile(uri)

    /** UI: cancel a live transfer (cleans its temp part + notifies the peer). */
    fun cancelFileTransfer(id: String) = FileTransferBridge.cancel(id)

    /** UI: drop finished transfer rows from the list. */
    fun clearFinishedTransfers() = FileTransferBridge.clearTerminal()

    /** Sends a `CapabilityUpdate` carrying the FULL current enabled set, only when it actually changed. */
    private fun sendCapabilityUpdate(channel: SessionChannel?) {
        val ch = channel ?: return
        val enabled = enabledCapabilityIds(capabilityIntents, capabilityGranted)
        if (enabled == lastSentCapabilities) return
        lastSentCapabilities = enabled
        ch.send(capabilityUpdateEnvelope(enabled))
    }

    // ---- Known Devices list (on-demand, this task) --------------------------------------------

    /**
     * Observable snapshot for the Known Devices screen: the remembered peer (0 or 1) mapped to a row
     * with its LIVE status + available actions via the pure [knownDeviceRows]. Reads the observable
     * [connectionState], so Compose recomposes the list as the link goes CONNECTED ⇄ reconnecting ⇄
     * offline. The remembered device itself is set at launch / on pair and cleared on Forget (which
     * also navigates away), so a plain field read for its identity is sufficient. Additive: no existing
     * state or constructor wiring is touched — the screen composes purely off this + the VM actions.
     */
    val knownDeviceRows: List<KnownDeviceRow>
        get() = knownDeviceRows(rememberedDevice, connectionState, model = null)

    /** Open the on-demand Known Devices list (from Welcome or the Connected / known-device screen). */
    fun openKnownDevices() { showKnownDevices = true }

    /** Leave the Known Devices list, returning to the underlying screen (Welcome / known-device). */
    fun closeKnownDevices() { showKnownDevices = false }

    /** Open the Features & Permissions screen (from Settings or the Connected screen). */
    fun openFeatures() { showFeatures = true }

    /** Leave the Features screen (and drop any un-consumed Mac prompt request). */
    fun closeFeatures() { showFeatures = false; pendingCapabilityPrompt = null }

    /** The screen consumes the one-shot Mac-triggered prompt so it auto-launches only once. */
    fun clearPendingCapabilityPrompt() { pendingCapabilityPrompt = null }

    /**
     * Inbound Mac `CapabilityRequest` (§8.4) — advisory only: bring the app forward and open the
     * Features screen with THIS capability HIGHLIGHTED. It sets NO intent and launches NO grant (that
     * would auto-enable gate-less caps like clipboard with zero consent); the user must toggle it
     * themselves. An unknown / non-promptable id (battery/ping) is a no-op. Runs on the main thread.
     */
    private fun handleCapabilityRequest(id: String) {
        val cap = capabilityForRequest(id) ?: return
        bringAppToForeground()
        pendingCapabilityPrompt = cap
        showFeatures = true
    }

    /** Bring [MainActivity] to the front so the Mac-triggered prompt is visible (singleTask reorder). */
    private fun bringAppToForeground() {
        runCatching {
            appCtx.startActivity(
                Intent(appCtx, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT),
            )
        }
    }

    // ---- Watchdogs -----------------------------------------------------------------------------

    private fun armPairingWatchdog(gen: Int) {
        cancelPairingWatchdog()
        val r = Runnable {
            if (gen != generation) return@Runnable
            pairingWatchdog = null
            onPairingTimeout()
        }
        pairingWatchdog = r
        main.postDelayed(r, pairingTimeoutMs)
    }

    private fun cancelPairingWatchdog() {
        pairingWatchdog?.let { main.removeCallbacks(it) }
        pairingWatchdog = null
    }

    private fun onPairingTimeout() {
        // The attempt stalled past PAIRING_TIMEOUT → F1. Fence the in-flight io callback and tear the
        // peer down. Leaves the store UNPINNED.
        dropActivePeer()
        generation++
        sasCode = null
        foundDevices = emptyList()
        screen = PairingScreen.FAILED_EXPIRED
    }

    private fun armDiscoveryWatchdog(gen: Int) {
        cancelDiscoveryWatchdog()
        val r = Runnable {
            if (gen != generation) return@Runnable
            discoveryWatchdog = null
            if (screen == PairingScreen.DISCOVERING) showTroubleshooterEntry = true
        }
        discoveryWatchdog = r
        main.postDelayed(r, discoveryTimeoutMs)
    }

    private fun cancelDiscoveryWatchdog() {
        discoveryWatchdog?.let { main.removeCallbacks(it) }
        discoveryWatchdog = null
    }

    override fun onCleared() {
        cancelPairingWatchdog()
        cancelDiscoveryWatchdog()
        stopNsd()
        stopTetherListener() // close the inbound USB listener + join its accept thread
        FileTransferBridge.setListener(null) // stop mirroring transfer snapshots into this (dying) VM
        teardownSession() // close the live control channel + unregister the battery receiver
        dropActivePeer() // unblocks the io thread
        generation++
        io.shutdown() // no new work; what is queued (a roster save) still runs, without main waiting
    }
}
