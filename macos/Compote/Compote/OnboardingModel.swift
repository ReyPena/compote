import Foundation
import AppKit
import Observation
import CompoteProtocol
import CompoteTransport

/// The three onboarding screens of the pairing displayer flow (Task 2):
/// M1 welcome → M2 Local-Network priming → M3 show-the-code.
enum OnboardingStep: Equatable {
    case welcome            // M1
    case localNetwork       // M2
    case showCode           // M3
    case pairing            // S1′ / M5 / M6 / M7 / MR2 / MR-mismatch (driven by PairingCoordinator)
    case connected          // Connected home screen (post-pair main window) — fixes the "stuck on paired" screen
    case doctor             // T′ connection doctor
}

/// UI model of the macOS Local-Network authorization, primed on M2. The real
/// `NWBrowser`/`NWListener` wiring (which surfaces the system prompt and can
/// later report `PolicyDenied` from `stateUpdateHandler`) lands in a subsequent
/// task; here it is a stub the flow can drive so the priming copy and the
/// `PolicyDenied` recovery banner (MR1) can be exercised.
enum LocalNetworkGrant: Equatable {
    case undetermined   // prompt not yet fired
    case granted        // user chose Allow → discovery can run
    case denied         // PolicyDenied → MR1 recovery banner + Open Settings
}

/// Onboarding-scoped observable state. Deliberately thin: it owns the flow step,
/// the Mac's own `DeviceIdentity`, and the QR/SAS/token material shown on M3.
/// All crypto/protocol lives in `CompoteTransport` (`QrToken`, `Sas`,
/// `DeviceIdentity`) — this class only orchestrates display + regeneration.
@MainActor
@Observable
final class OnboardingModel {
    var step: OnboardingStep = .welcome

    /// Local-Network authorization state for M2, now driven by the REAL listener's
    /// `stateUpdateHandler`: `.granted` once the listener binds + advertises, `.denied`
    /// on a policy denial (drives the MR1 recovery banner). A `#if DEBUG` control can
    /// still force it for verification.
    var localNetworkGrant: LocalNetworkGrant = .undetermined

    // MARK: M3 show-the-code material

    /// One-time token validity (`QR_TOKEN_TTL`, PROTOCOL.md §5.2 = 120 s). The
    /// design's "new code in 4:58" copy is illustrative; the protocol value is
    /// the source of truth, so the countdown starts at 2:00 and auto-refreshes.
    static let tokenTTL: TimeInterval = 120

    /// The Mac's own identity — the QR encodes this device's id + cert fingerprint,
    /// and the real listener presents it as its mutual-TLS `SecIdentity`.
    private(set) var identity: DeviceIdentity?

    /// The app's `CompoteIdentity` (capabilities + device_id) exchanged over the wire.
    private let compoteIdentity: CompoteIdentity
    /// Persistent TOFU pin store for real pairings (never the loopback's in-memory store).
    private let trustStore: TrustStore

    /// Persisted display-only record of the last paired device, so relaunch can skip onboarding and
    /// show it before the reconnect completes. Written on a real pair, cleared on Forget.
    private let rememberedStore: RememberedDeviceStoring

    /// The real inbound network path: advertises `_compote._tcp`, accepts inbound peers,
    /// and feeds each into the responder pairing flow. Production, not DEBUG.
    let listener: ListenerService

    /// Friendly device name (for the M3 address block + "Waiting for …" copy).
    let deviceName: String
    /// Resolvable host for the QR `ep` and the shown address — the real advertised IP
    /// once the listener binds, this Mac's hostname until then.
    private(set) var host: String
    /// The real bound listener port, or 0 until the listener has advertised.
    private(set) var port: Int = 0

    /// Canonical `compote://pair?...` URI built by `QrToken.build`. Rendered as a
    /// real, scannable QR by `QRCodeView` (CoreImage).
    private(set) var qrURI: String = ""
    /// One-time token expiry; drives the M3 countdown + auto-refresh.
    private(set) var expiresAt: Date = .distantFuture

    /// The current one-time token bytes (single-use, TTL-bounded).
    private(set) var token: Data = Data()

    // MARK: Responder pairing (S1′ → M6)

    /// Drives the S1′/M5/M6/M7/MR2/MR-mismatch screens from the real protocol outcome.
    let pairing = PairingCoordinator()

    /// App-level state to publish device info / battery / status into. Set once by `CompoteApp` after
    /// construction (weak to avoid a retain cycle; `AppState` outlives this model). Nil in the offscreen
    /// snapshot path, where AppState is injected directly.
    @ObservationIgnored weak var appState: AppState? {
        didSet {
            // Privacy sweep: when AppState clears its in-memory mirrored list (notifications toggled
            // off / forget / fresh connect), also purge the delivered macOS Notification Center
            // banners we posted. Uses `_notifier?` so it never force-creates the presenter.
            appState?.onMirroredNotificationsCleared = { [weak self] in self?._notifier?.removeAllMirrored() }
        }
    }

    /// The persistent post-pair control channel, or nil when offline / no channel (loopback). Owned
    /// here so a Disconnect / Forget / reconnect can tear it down and rebuild it. `@ObservationIgnored`:
    /// it is imperative session plumbing, not observable UI state.
    @ObservationIgnored private var liveSession: LiveSession?

    /// The link the current live session is running over (Wi-Fi = the inbound responder path; USB = a
    /// pinned dial to the tether gateway). Tracked so a Wi-Fi session can prefer/switch to USB and so
    /// the coordinator won't redundantly re-dial USB while already on it. `@ObservationIgnored` — the
    /// observable projection lives in `AppState.activeTransport`.
    @ObservationIgnored private var activeTransport: ConnectionTransport?

    /// Detects the USB-tether link and dials the phone gateway over the EXISTING pinned mTLS path
    /// (pinned-only — never TOFU on USB). Owned here so it can be armed on launch and cancelled on a
    /// user Disconnect/Forget (so a link change can never resurrect a torn-down session).
    /// `@ObservationIgnored` — imperative session plumbing.
    @ObservationIgnored private let usbConnectivity: UsbConnectivityCoordinator

    /// Backing store for the lazily-created presenter. Optional (not `lazy`) so the privacy sweep can
    /// no-op via `_notifier?` when nothing was ever posted — never force-creating the presenter (and
    /// thus never touching `UNUserNotificationCenter`) just to remove nothing.
    @ObservationIgnored private var _notifier: NotificationPresenting?

    /// Bidirectional clipboard sync. Owned here so it starts/stops with the live session AND the
    /// `clipboard` capability (never runs when the capability is off). `@ObservationIgnored` — session
    /// plumbing, not observable UI state.
    @ObservationIgnored private let clipboardSync = ClipboardSync()

    /// Bidirectional file transfer (drop zone / "Send file…" out; inbound offers → ~/Downloads).
    /// Owned here so it binds to the live session AND the `files` capability; publishes progress into
    /// `AppState`. `@ObservationIgnored` — session plumbing, not observable UI state.
    @ObservationIgnored private let fileTransfers = FileTransferService()

    /// The phone-gallery browser (§8.8): enumerates the phone's photos/videos into a lazy grid and
    /// requests thumbnails/downloads over the live session. Owned here so it binds to the session AND
    /// the `photos` capability; the listing + thumbnails live in memory only. Exposed so the Connected
    /// screen can inject it into the environment. `@ObservationIgnored` — session plumbing.
    @ObservationIgnored let photoGallery = PhotoGalleryModel()

    /// The Messages/SMS screen (§8.9): lists the phone's conversations, opens threads, and sends texts
    /// over the live session. Owned here so it binds to the session AND the `messages` capability; the
    /// conversations, threads, and bodies live in memory only. Exposed so the Connected screen can
    /// inject it into the environment. `@ObservationIgnored` — session plumbing.
    @ObservationIgnored let messages = MessagesModel()

    /// The Contacts browser (§8.10): lists/searches the phone's contacts and opens per-contact detail
    /// over the live session. Owned here so it binds to the session AND the `contacts` capability; the
    /// contact book lives in memory only. Exposed so the Connected screen can inject it into the
    /// environment. `@ObservationIgnored` — session plumbing.
    @ObservationIgnored let contacts = ContactsModel()

    /// Bounds how long a TERMINAL transfer card lingers before it self-clears. `@ObservationIgnored` —
    /// imperative plumbing, not observable UI state.
    @ObservationIgnored private var transferClearTask: Task<Void, Never>?

    /// The single serial loop draining `FileTransferService.progressStream` (M-P2-4). App-lifetime;
    /// `@ObservationIgnored` — imperative plumbing, not observable UI state.
    @ObservationIgnored private var progressConsumerTask: Task<Void, Never>?

    /// Native macOS notification presenter for mirrored phone notifications. Created lazily on first
    /// use (the first mirrored notification / the first time the phone shares notifications) so a
    /// normal launch never touches `UNUserNotificationCenter` until it's needed.
    private var notifier: NotificationPresenting {
        if let existing = _notifier { return existing }
        let created = makeNotifier()
        _notifier = created
        return created
    }

    private func makeNotifier() -> NotificationPresenting {
        let mirror = UserNotificationMirror()
        // A Mac-side dismiss (swipe-away / action) → round-trip a NotificationAction{DISMISS}.
        mirror.onDismiss = { [weak self] key in
            Task { @MainActor in self?.dismissMirroredNotification(key) }
        }
        return mirror
    }

    /// The pinned peer's `device_id`, for the Forget/unpin path.
    private(set) var connectedDeviceID: String = ""

    /// True after the user taps **Disconnect** — suppresses auto-reconnect (the listener rejects a
    /// re-dial) until they tap **Reconnect**. A *liveness* drop (peer away) leaves this false, so the
    /// phone reappearing reconnects automatically.
    private(set) var userDisconnected = false

    /// Bounds the auto-reconnect wait: if the remembered peer hasn't re-dialled within
    /// `reconnectWindow`, flip the Connected screen from "Reconnecting…" to "<name> · offline" (with a
    /// Reconnect affordance). Cancelled the instant a live session is adopted. `@ObservationIgnored` —
    /// imperative plumbing, not observable UI state.
    @ObservationIgnored private var reconnectTimeoutTask: Task<Void, Never>?

    /// How long to show "Reconnecting…" on launch / after a manual Reconnect before falling back to
    /// paired-offline. The Mac is the responder, so this only bounds the *display*: the listener keeps
    /// running and a later re-dial still re-links automatically.
    static let reconnectWindow: TimeInterval = 8

    #if DEBUG
    /// In-process loopback initiator (the Swift analogue of Android's LoopbackPairing) — the debug
    /// scaffolding that lets the responder screens run against a real handshake with no phone.
    @ObservationIgnored
    private(set) lazy var loopback = LoopbackController(
        appDevice: identity ?? ((try? DeviceIdentity.generate()) ?? loopbackFallbackIdentity()))

    private func loopbackFallbackIdentity() -> DeviceIdentity {
        // Unreachable in practice (generate never fails on a supported OS); keeps `lazy` total.
        try! DeviceIdentity.generate()
    }
    #endif

    init(rememberedStore: RememberedDeviceStoring? = nil, trustStore: TrustStore? = nil) {
        self.deviceName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        self.host = ProcessInfo.processInfo.hostName
        let device = IdentityStore.loadOrCreate()   // stable across launches (Keychain / container)
        self.identity = device
        let compoteIdentity = OnboardingModel.makeCompoteIdentity(deviceID: device.deviceID)
        self.compoteIdentity = compoteIdentity
        let resolvedTrust = trustStore ?? OnboardingModel.makeTrustStore()
        self.trustStore = resolvedTrust
        self.rememberedStore = rememberedStore ?? FileRememberedDeviceStore.makeDefault()
        self.listener = ListenerService(device: device, identity: compoteIdentity,
                                        trustStore: resolvedTrust, friendlyName: deviceName)
        // USB path: a wired-ethernet link monitor + a pinned-only gateway dialer over the SAME mTLS
        // path as Wi-Fi. Constructed here, started on launch (`routeOnLaunch`) so it monitors from the
        // first run; the pinned dial only fires once a peer is pinned.
        self.usbConnectivity = UsbConnectivityCoordinator(
            monitor: NWUsbLinkMonitor(),
            dialer: NetworkUsbDialer(localDevice: device, localIdentity: compoteIdentity,
                                     trustStore: resolvedTrust, peerNameHint: "your phone"))
        regenerate()
        wireListener()
        wireUsbConnectivity()
        // Publish transfer progress into AppState on the main actor; arm the self-clear on a terminal.
        // M-P2-4: drain the service's ORDERED progress stream from ONE serial main-actor loop, so
        // ticks can never reorder (no backward bar jump / no `.transferring` after `.completed`). The
        // old per-tick `Task { @MainActor }` hop gave no ordering guarantee.
        progressConsumerTask = Task { [weak self] in
            guard let stream = self?.fileTransfers.progressStream else { return }
            for await progress in stream {
                guard let self else { return }
                self.applyTransferProgress(progress)
            }
        }
        // A gallery photo download is answered by a FileOffer over the shared file engine. Arm the
        // receiver's correlation gate on each download so a photos-only session (files off) accepts
        // that answering offer — and ONLY that offer, never an unsolicited one.
        photoGallery.onDownloadRequested = { [fileTransfers] in fileTransfers.notePhotoDownloadRequested() }
    }

    /// Applies one file-transfer progress/lifecycle tick to `AppState` and, on a terminal outcome,
    /// schedules the card to self-clear after a short beat so the result stays visible momentarily.
    private func applyTransferProgress(_ progress: FileTransferProgress) {
        appState?.updateTransfer(progress)
        guard progress.isTerminal else { transferClearTask?.cancel(); transferClearTask = nil; return }
        transferClearTask?.cancel()
        transferClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled else { return }
            self.appState?.clearTransfer(id: progress.id)
        }
    }

    /// Launch routing (call once after `appState` is wired). If a device was paired in a prior run
    /// AND its pin is still present (`LaunchRoute.resume`), SKIP onboarding: publish the remembered
    /// device immediately (indicator "Reconnecting…"), keep the listener up so the pinned peer's
    /// re-dial takes the `.ready` reconnect path, and bound the wait so it falls back to
    /// "<name> · offline" + Reconnect. First run — or a roster whose pin was cleared/lost — runs
    /// onboarding (`.onboarding`, resting on `.welcome`), so we never resume into a dead reconnect
    /// where no SAS could ever complete. Returns the route it took (for the self-test).
    @discardableResult
    func routeOnLaunch() -> LaunchRoute {
        usbConnectivity.start()   // monitor the USB tether from launch (dial only fires once pinned).
        let route = LaunchRoute.decide(remembered: rememberedStore.load()) { [trustStore] deviceID in
            trustStore.pinned(deviceID: deviceID) != nil   // gate on the REAL pin, not just the roster.
        }
        guard case .resume(let remembered) = route else { return route }
        connectedDeviceID = remembered.deviceID
        let device = ConnectedDevice(name: remembered.name, manufacturer: remembered.manufacturer,
                                     model: remembered.model, capabilities: Set(remembered.capabilities))
        appState?.peerReconnecting(device)
        step = .connected
        listener.start()          // responder: keep listening; the pinned re-dial re-links invisibly.
        armReconnectWindow()
        return route
    }

    /// Arms (or re-arms) the bounded reconnect display window: after `reconnectWindow` with no live
    /// session, flip to paired-offline. Cancelled by `enterConnected`.
    private func armReconnectWindow() {
        reconnectTimeoutTask?.cancel()
        reconnectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.reconnectWindow))
            guard let self, !Task.isCancelled else { return }
            if self.liveSession == nil { self.appState?.peerWentOffline() }
        }
    }

    /// Wires the real listener's outcomes into the flow: a bound endpoint updates the QR + shown
    /// address (and marks Local-Network granted), a policy denial drives MR1, and a real inbound
    /// peer starts the responder pairing screens.
    private func wireListener() {
        listener.onAdvertising = { [weak self] host, port in
            guard let self else { return }
            self.host = host
            self.port = Int(port)
            self.localNetworkGrant = .granted
            self.regenerate()      // rebuild the QR + address against the REAL endpoint
        }
        listener.onDenied = { [weak self] in
            guard let self else { return }
            self.localNetworkGrant = .denied
            if self.step == .showCode { self.step = .localNetwork }   // surface the MR1 banner (M2)
        }
        // Bound an inbound accept ONLY when we are NOT showing a first-time pairing code: on the
        // Connected/reconnect screen we expect a sub-second pinned `.ready` re-dial (no SAS UI), so a
        // parked stray must self-clear. On `.showCode` a real SAS pair legitimately parks on the human
        // confirm (up to PAIRING_TIMEOUT) and must not be cut by the watchdog.
        listener.shouldBoundAccept = { [weak self] in self?.step != .showCode }
        listener.onInboundSession = { [weak self] session in
            guard let self else { session.teardown(); return }
            // Accept an inbound peer while (a) showing the code — the initial pairing — or (b) already
            // on the Connected screen and NOT user-disconnected — a liveness reconnect (the pinned peer
            // re-dials; the handshake takes the `.ready` reconnect path invisibly behind ConnectedView).
            // Any other screen, or a user-initiated Disconnect, tears the inbound down.
            let reconnecting = self.step == .connected && !self.userDisconnected
            guard self.step == .showCode || reconnecting else { session.teardown(); return }
            if self.step == .showCode { self.step = .pairing }   // reconnect stays on the Connected screen
            self.pairing.start(session)
        }
    }

    /// Wires the USB coordinator: it queries the current pinned peer / disconnect flag / transport, and
    /// calls back to publish link availability and to adopt a pinned peer reached over the tether.
    private func wireUsbConnectivity() {
        usbConnectivity.pinnedDeviceID = { [weak self] in
            guard let self, !self.connectedDeviceID.isEmpty else { return nil }
            return self.connectedDeviceID
        }
        usbConnectivity.isUserDisconnected = { [weak self] in self?.userDisconnected ?? false }
        usbConnectivity.currentTransport = { [weak self] in self?.activeTransport }
        usbConnectivity.onLinkChanged = { [weak self] link in self?.appState?.usbLinkChanged(link) }
        // A pinned peer reached over the tether: adopt it exactly like a Wi-Fi reconnect, but tagged as
        // the USB transport. Cleanly replaces any Wi-Fi session (startLiveSession ends the old first).
        usbConnectivity.onAdopt = { [weak self] peer in self?.enterConnected(peer, transport: .usb) }
    }

    // MARK: Connected home screen + live session

    /// A trusted, live peer arrived (initial pair or reconnect, over Wi-Fi or USB): publish its info to
    /// `AppState`, show the Connected home screen, and adopt the persistent control channel as a
    /// `LiveSession`. `transport` records the link so the Connected screen shows "over USB"/"over Wi-Fi"
    /// and the USB coordinator won't redundantly re-dial while already on USB.
    func enterConnected(_ peer: PairedPeer, transport: ConnectionTransport = .wifi) {
        reconnectTimeoutTask?.cancel()   // the peer arrived — stop the offline fallback.
        reconnectTimeoutTask = nil
        activeTransport = transport
        let device = ConnectedDevice(name: peer.name, manufacturer: peer.manufacturer,
                                     model: peer.model, capabilities: peer.capabilities)
        appState?.peerConnected(device, transport: transport)
        connectedDeviceID = peer.deviceID
        userDisconnected = false
        step = .connected
        // Remember this device (display-only) so the next launch shows it before reconnect completes.
        rememberedStore.save(RememberedDevice(
            deviceID: peer.deviceID, name: peer.name, manufacturer: peer.manufacturer,
            model: peer.model, capabilities: Array(peer.capabilities)))
        startLiveSession(peer.channel)
        // Prefer USB for throughput: if we just came up on Wi-Fi but a tether is already present, dial
        // USB and switch. (No-op when already on USB, or when no USB link is up.)
        if transport == .wifi { usbConnectivity.reconsider() }
    }

    private func startLiveSession(_ channel: LiveChannel?) {
        liveSession?.end()
        liveSession = nil
        clipboardSync.stop()   // no clipboard sync until a fresh CapabilityUpdate re-enables it.
        fileTransfers.detach()   // and no file transfers until a session + the files capability.
        photoGallery.detach()    // and no gallery browsing until a session + the photos capability.
        messages.detach()        // and no messaging until a session + the messages capability.
        contacts.detach()        // and no contacts browsing until a session + the contacts capability.
        guard let channel else { return }   // loopback / channel-less reconnect: connected, no live loop.
        let session = LiveSession(
            channel: channel,
            onBattery: { [weak self] reading in
                Task { @MainActor in self?.appState?.updateBattery(reading) }
            },
            onCapabilities: { [weak self] caps in
                Task { @MainActor in self?.applyCapabilities(caps) }
            },
            onNotification: { [weak self] notification in
                Task { @MainActor in self?.handleMirroredNotification(notification) }
            },
            onNotificationRemoved: { [weak self] key in
                Task { @MainActor in self?.handleNotificationRemoved(key: key) }
            },
            onClipboard: { [weak self] text, _ in
                Task { @MainActor in self?.handleInboundClipboard(text: text) }
            },
            // File frames route straight into the service off-main, in order (never a per-chunk main
            // hop, which could reorder). Gating + destination/size policy live in the service. A photo
            // download's answering `FileOffer` (§8.8) rides this same receiver — no separate path.
            onFileFrame: { [fileTransfers] env in fileTransfers.handleInboundFrame(env) },
            // Photos frames (§8.8) feed the gallery grid on the main actor. Names/ids are never logged.
            onPhotoListing: { [weak self] listing in
                Task { @MainActor in self?.photoGallery.applyListing(listing) }
            },
            onPhotoThumbnail: { [weak self] thumb in
                Task { @MainActor in self?.photoGallery.applyThumbnail(thumb) }
            },
            // Messages frames (§8.9) feed the messages model on the main actor. Bodies/addresses are
            // never logged; held in memory only.
            onSmsConversationList: { [weak self] list in
                Task { @MainActor in self?.messages.applyConversationList(list) }
            },
            onSmsThread: { [weak self] thread in
                Task { @MainActor in self?.messages.applyThread(thread) }
            },
            onSmsSendResult: { [weak self] result in
                Task { @MainActor in self?.messages.applySendResult(result) }
            },
            onSmsIncoming: { [weak self] incoming in
                Task { @MainActor in self?.messages.applyIncoming(incoming) }
            },
            // Contacts frames (§8.10) feed the contacts model on the main actor. Names/numbers/emails
            // are never logged; held in memory only.
            onContactsList: { [weak self] list in
                Task { @MainActor in self?.contacts.applyContactsList(list) }
            },
            onContactDetail: { [weak self] detail in
                Task { @MainActor in self?.contacts.applyContactDetail(detail) }
            },
            onDrop: { [weak self] in
                Task { @MainActor in self?.sessionDropped() }
            })
        liveSession = session
        fileTransfers.attach(sender: session)   // bind the outbound seam; `files` gate applied on update.
        photoGallery.attach(requester: session)   // bind the photos seam; `photos` gate applied on update.
        messages.attach(sender: session)   // bind the messages seam; `messages` gate applied on update.
        contacts.attach(requester: session)   // bind the contacts seam; `contacts` gate applied on update.
    }

    /// Applies the phone's authoritative live capability set. When `notifications` FIRST becomes
    /// enabled this session, request macOS notification authorization (so the first mirrored banner
    /// can actually show); a denial degrades gracefully to the in-app list only.
    private func applyCapabilities(_ caps: Set<String>) {
        let wasEnabled = appState?.notificationsEnabled ?? false
        appState?.updateEnabledCapabilities(caps)
        if !wasEnabled, appState?.notificationsEnabled == true { notifier.requestAuthorization() }
        // Start/stop clipboard sync strictly with the live `clipboard` capability. Requires a live
        // session (the outbound seam) — a channel-less loopback reconnect stays clipboard-inert.
        if appState?.clipboardEnabled == true, let session = liveSession {
            clipboardSync.start(sender: session)
        } else {
            clipboardSync.stop()
        }
        // Follow the phone's live `files` capability: enabling lets the drop zone / picker send and
        // lets inbound offers save to ~/Downloads; disabling cancels any active transfer and declines
        // new offers. The `photos` capability ALSO arms the receiver, because a photo download (§8.8)
        // is answered with a `FileOffer` over this same engine — but ONLY to catch that answering offer:
        // under a photos-only session (files off) an offer is accepted only when it correlates to a
        // pending PhotoDownloadRequest, so an unsolicited offer can never save an arbitrary file. When
        // `files` is on, any offer is accepted (unchanged). Requires a live session (the outbound seam).
        let live = liveSession != nil
        let filesLive = appState?.filesEnabled == true && live
        let photosLive = appState?.photosEnabled == true && live
        fileTransfers.setReceivePolicy(filesEnabled: filesLive, photosOnly: !filesLive && photosLive)
        // Follow the phone's live `photos` capability: enabling lets the gallery enumerate + thumbnail
        // + download; disabling clears the in-memory listing/thumbnails at once (privacy). Requires a
        // live session (the outbound seam) — a channel-less loopback reconnect stays gallery-inert.
        photoGallery.setEnabled(appState?.photosEnabled == true && liveSession != nil)
        // Follow the phone's live `messages` capability: enabling lets the Messages screen list
        // conversations, open threads, and send; disabling clears every conversation/thread/body at
        // once (privacy). Requires a live session (the outbound seam) — a channel-less loopback
        // reconnect stays messaging-inert. A Play-flavor phone never confirms `messages`, so it stays off.
        messages.setEnabled(appState?.messagesEnabled == true && liveSession != nil)
        // Follow the phone's live `contacts` capability: enabling lets the Contacts screen list, search,
        // and open detail; disabling clears the in-memory contact book at once (privacy). Requires a
        // live session (the outbound seam) — a channel-less loopback reconnect stays contacts-inert.
        contacts.setEnabled(appState?.contactsEnabled == true && liveSession != nil)
    }

    /// Inbound `Clipboard` from the phone: apply it to the pasteboard via `ClipboardSync` (which also
    /// arms the loop guard so the poller doesn't echo it back). Gated on the live `clipboard`
    /// capability; text is NEVER logged.
    private func handleInboundClipboard(text: String) {
        guard appState?.clipboardEnabled == true else { return }
        clipboardSync.apply(text: text)
    }

    /// A mirrored notification arrived from the phone: record it in the in-memory recent list and
    /// post a native banner. Gated on the live `notifications` capability — a disabled capability
    /// retains nothing and posts nothing. Never logs title/text (sensitive content).
    private func handleMirroredNotification(_ notification: MirroredNotification) {
        guard appState?.notificationsEnabled == true else { return }
        appState?.noteNotification(notification)
        notifier.present(notification)
    }

    /// The phone removed/dismissed a notification: drop the in-memory entry and the native banner.
    private func handleNotificationRemoved(key: String) {
        appState?.removeNotification(key: key)
        notifier.remove(key: key)
    }

    /// The user dismissed a mirrored notification on the Mac (swipe-away, banner action, or the
    /// in-app Dismiss control): tell the phone to cancel the original (`NotificationAction{DISMISS}`)
    /// and drop it locally (list + native banner).
    func dismissMirroredNotification(_ key: String) {
        liveSession?.dismissNotification(key: key)
        appState?.removeNotification(key: key)
        notifier.remove(key: key)
    }

    /// **Ask to enable** (from the Connected screen's shares panel): send an advisory
    /// `CapabilityRequest` over the live session and mark the capability "Asked…" in `AppState`. The
    /// phone still prompts its user; the row only flips to Active when the phone confirms the
    /// capability in a subsequent `CapabilityUpdate` (never optimistically). A no-op with no live
    /// session (the panel only shows the control while connected).
    func requestCapability(_ capability: String) {
        appState?.markCapabilityRequested(capability)
        liveSession?.requestCapability(capability)
    }

    // MARK: File transfer (Connected screen: drop zone + "Send file…", inbound offers)

    /// **Send file…** (from the Connected screen or the menu): present an `NSOpenPanel`; the user's
    /// choice grants sandbox read access to that file (no broad entitlement needed), then stream it to
    /// the phone. A no-op unless a live session has the `files` capability enabled.
    func presentSendPanel() {
        guard canSendFiles else { return }
        // M-P2-5: a menu-bar / accessory app is not the active app when the user clicks the menu item,
        // so a bare `runModal()` can open the picker BEHIND other apps. Activate first so it comes to
        // the front and takes key focus.
        NSApplication.shared.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false        // folders are out of scope (single-file MVP).
        panel.allowsMultipleSelection = false
        panel.prompt = "Send"
        panel.message = "Choose a file to send to \(appState?.device?.name ?? "your phone")."
        if panel.runModal() == .OK, let url = panel.url { fileTransfers.send(url: url) }
    }

    /// A file dropped onto the Connected screen's drop zone (Finder grants sandbox access to the
    /// dropped item): stream the first one to the phone. A no-op unless files are live-enabled.
    func sendDroppedFiles(_ urls: [URL]) {
        guard canSendFiles, let url = urls.first else { return }
        fileTransfers.send(url: url)
    }

    /// Cancels the in-flight transfer (the transfer card's Cancel): stops the peer + cleans up locally.
    func cancelTransfer() { fileTransfers.cancelActive() }

    /// Whether a file can be sent right now (live session + `files` capability enabled).
    var canSendFiles: Bool { appState?.filesEnabled == true && liveSession != nil }

    /// A liveness drop (transport failed / idle timeout / EOF): flip to paired-offline but keep the
    /// pin + device info. Auto-reconnect stays enabled, so the phone reappearing re-links.
    private func sessionDropped() {
        liveSession = nil
        activeTransport = nil   // no live session → the coordinator may dial USB again on the next link event.
        clipboardSync.stop()
        fileTransfers.detach()   // any in-flight transfer unwinds as interrupted (part retained for resume).
        photoGallery.detach()    // drop the in-memory listing/thumbnails (privacy).
        messages.detach()        // drop the in-memory conversations/threads/bodies (privacy).
        contacts.detach()        // drop the in-memory contact book (privacy).
        appState?.peerWentOffline()
    }

    /// **Disconnect** (from the Connected screen's confirm dialog): end the live session and stay
    /// paired-offline; suppress auto-reconnect until the user asks. Does NOT unpair.
    func disconnect() {
        userDisconnected = true
        usbConnectivity.cancelInFlight()   // an in-flight USB dial must NOT resurrect this Disconnect.
        activeTransport = nil
        liveSession?.end()
        liveSession = nil
        clipboardSync.stop()
        fileTransfers.detach()
        photoGallery.detach()
        messages.detach()
        contacts.detach()
        appState?.peerWentOffline()
    }

    /// **Reconnect** (re-check / re-arm): re-enable inbound so the pinned phone's next dial re-links
    /// (the Mac is a responder, so it waits for the phone rather than dialing out). Shows
    /// "Reconnecting…" again and re-arms the bounded window; the listener is (re)started idempotently.
    func reconnect() {
        userDisconnected = false
        listener.start()   // idempotent — ensures we're listening after a manual re-check.
        if let device = appState?.device { appState?.peerReconnecting(device) }
        armReconnectWindow()
        usbConnectivity.reconsider()   // if a tether is up, prefer a USB re-dial straight away.
    }

    /// **Forget this device** (unpair): tear down the session, remove the pin, and return to the
    /// resting state ready to pair again. The only path that removes a pin outside MR2.
    func forgetPeer() {
        reconnectTimeoutTask?.cancel()
        reconnectTimeoutTask = nil
        usbConnectivity.cancelInFlight()   // no USB re-adopt after unpair.
        activeTransport = nil
        liveSession?.end()
        liveSession = nil
        clipboardSync.stop()
        fileTransfers.detach()
        fileTransfers.purgePartials()   // SF-1: peer gone — no resume across a re-pair; purge partials now.
        photoGallery.detach()
        messages.detach()
        contacts.detach()
        transferClearTask?.cancel()
        transferClearTask = nil
        pairing.cancel()
        if !connectedDeviceID.isEmpty { trustStore.unpin(deviceID: connectedDeviceID) }
        connectedDeviceID = ""
        userDisconnected = false
        rememberedStore.clear()   // no longer remembered — next launch runs onboarding.
        appState?.peerForgotten()
        advance(to: .showCode)    // stay listening, ready to pair a fresh device.
    }

    /// Builds the app's `CompoteIdentity` (capabilities + device_id) for the wire handshake.
    private static func makeCompoteIdentity(deviceID: String) -> CompoteIdentity {
        var id = CompoteIdentity()
        id.deviceID = deviceID
        id.deviceType = .desktop
        id.protocolVersion = 1
        // The Mac RECEIVES battery from the phone, so it advertises `battery` incoming (negotiation
        // is directional). It never sends battery, so `battery` is not outgoing. `ping` is bidirectional.
        id.incomingCapabilities = [Capability.ping, Capability.battery]
        id.outgoingCapabilities = [Capability.ping]
        return id
    }

    /// Persistent TOFU store under Application Support; falls back to in-memory if unavailable.
    private static func makeTrustStore() -> TrustStore {
        let fm = FileManager.default
        if let base = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true) {
            let dir = base.appendingPathComponent("Compote/trust", isDirectory: true)
            if let store = try? FileTrustStore(directory: dir) { return store }
        }
        return InMemoryTrustStore()
    }

    // MARK: Pairing navigation

    #if DEBUG
    /// Debug scenario entry (mirrors Android's): drive the loopback into PIN / REJECT /
    /// IDENTITY_CHANGED / QR so every responder screen is reachable for verification.
    func startLoopbackPairing(_ scenario: LoopbackPairingSession.Scenario) {
        step = .pairing
        pairing.start(loopback.session(scenario))
    }
    #endif

    /// MR2 "Forget & pair again": clear the stale pin, then re-pair fresh (never a silent re-TOFU).
    func forgetAndPairAgain() {
        #if DEBUG
        pairing.forgetAndPairAgain(unpin: { self.loopback.unpinPeer() },
                                   repair: { self.startLoopbackPairing(.pin) })
        #else
        step = .showCode
        #endif
    }

    /// Retry after MR-mismatch / failure: cancel and go back to M3 for a fresh code.
    func retryPairing() {
        pairing.cancel()
        advance(to: .showCode)
    }

    /// "Not now" from MR2 — abandon the attempt and return to M3.
    func dismissPairing() {
        pairing.cancel()
        step = .showCode
    }

    func openDoctor() { step = .doctor }

    // MARK: Navigation

    func advance(to next: OnboardingStep) {
        // Land on M3 with a fresh token so the countdown is honest.
        if next == .showCode { regenerate() }
        step = next
    }

    /// M2 Continue: starts the real listener/advertiser, which fires the macOS Local-Network prompt
    /// on first use. Advances to M3 optimistically; the listener's real callbacks then refine the
    /// shown endpoint (`onAdvertising`) or bounce back here with the MR1 banner (`onDenied`).
    func continueFromPriming() {
        guard localNetworkGrant != .denied else { return }   // MR1 stays up until access is restored
        listener.start()
        advance(to: .showCode)
    }

    // MARK: Token / QR / SAS regeneration ("Show a new code")

    /// Regenerates the one-time token and rebuilds the QR URI + SAS code, resetting
    /// the expiry countdown. Called on entry to M3, on manual refresh, and on TTL
    /// expiry auto-refresh.
    ///
    /// The real SAS is NOT shown here — it can only be derived AFTER a peer connects and the
    /// commit-reveal completes (PROTOCOL.md §5.1/§7.9). It appears on the S1′ confirm screen once a
    /// real phone connects; M3 shows only the QR + the Mac's real address + the token countdown.
    func regenerate() {
        let fresh = Data((0..<QrToken.tokenLen).map { _ in UInt8.random(in: 0...255) })
        token = fresh
        if let identity {
            let certDER = Data(identity.certificateDER)
            qrURI = (try? QrToken.build(
                host: host, port: port, deviceID: identity.deviceID,
                certDER: certDER, token: fresh)) ?? ""
        }
        let expiry = Date().addingTimeInterval(Self.tokenTTL)
        expiresAt = expiry
        // Register this QR's one-time token with the listener so a phone that SCANS this QR can pair
        // via the token auto-pin path (single-use + TTL). No-QR add-by-address dials still use SAS.
        listener.registerToken(fresh, expiresAt: expiry)
    }

    /// `mm:ss` remaining until the current token expires (clamped at 0).
    func countdownString(now: Date) -> String {
        let remaining = max(0, Int(expiresAt.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", remaining / 60, remaining % 60)
    }

    func secondsRemaining(now: Date) -> TimeInterval {
        expiresAt.timeIntervalSince(now)
    }

    /// The stubbed address a phone would use for the add-by-IP rung (§6-F).
    var addressString: String { "\(host):\(port)" }

    /// True once the real listener has bound a port (so `addressString` is a real, dialable
    /// endpoint — never the `:0` ephemeral-port artifact that reads as broken to a layperson).
    var hasResolvedAddress: Bool { port > 0 }
}
