import Foundation
import Network
import CompoteProtocol
import CompoteTransport

/// A handle to the kept-open, post-pair control channel: the same mutual-TLS transport the handshake
/// ran over (so any bytes already buffered after the last pairing frame are preserved), plus the
/// underlying `NWConnection` for liveness monitoring + teardown. `RealPairingSession` hands one of
/// these to `LiveSession` on a successful pair instead of cancelling the socket.
///
/// `@unchecked Sendable`: `NWConnection` isn't `Sendable`, but it is used only from the listener
/// queue / the session's own read thread, never concurrently mutated.
struct LiveChannel: @unchecked Sendable {
    /// The blocking frame transport over the live connection (reused from pairing — do NOT rewrap the
    /// `NWConnection`, which would drop `FramedConnection`'s buffered bytes).
    let transport: FrameTransport
    /// The live connection, for `stateUpdateHandler` liveness + `cancel()` on teardown. Nil in the
    /// in-memory self-test path (no socket; drop is detected purely via the read loop / EOF).
    let connection: NWConnection?
}

/// Owns a persistent post-pair session: runs a background receive loop that routes incoming
/// `Envelope`s (handling `Battery`, ignoring unknown bodies forward-compatibly) and monitors
/// liveness (transport `.failed`/`.cancelled` + a read/heartbeat idle timeout). On any drop it fires
/// `onDrop` exactly once; `end()` tears the channel down idempotently with no socket/thread leak.
///
/// The read loop runs on a dedicated `Thread` (not the global pool) because `readFrame()` blocks for
/// the session's lifetime. Callbacks are `@Sendable` and hop to the main actor at the call site.
final class LiveSession: @unchecked Sendable {
    private let channel: LiveChannel
    private let onBattery: @Sendable (BatteryReading) -> Void
    private let onCapabilities: @Sendable (Set<String>) -> Void
    private let onNotification: @Sendable (MirroredNotification) -> Void
    private let onNotificationRemoved: @Sendable (String) -> Void
    /// An inbound `Clipboard{text, at_ms}` (phone → Mac). Delivered off-main; the app hops to the
    /// main actor at the call site to apply it to the pasteboard. Text is NEVER logged here.
    private let onClipboard: @Sendable (String, Int64) -> Void
    /// An inbound file-transfer frame (`FileOffer/Accept/Chunk/Complete/Cancel`), handed to the file
    /// service off-main IN ARRIVAL ORDER (never reordered — chunk offsets are contiguous). File bytes
    /// are NEVER logged here.
    private let onFileFrame: @Sendable (CompoteEnvelope) -> Void
    /// An inbound `PhotoListing` (phone → Mac, PROTOCOL.md §8.8): one page of library metadata (no
    /// pixels). Delivered off-main; the app hops to the main actor to feed the gallery grid model.
    /// Photo names/ids are NEVER logged here.
    private let onPhotoListing: @Sendable (CompotePhotoListing) -> Void
    /// An inbound `PhotoThumbnail` (phone → Mac): one downscaled JPEG for a requested item. Delivered
    /// off-main; the app hops to the main actor to decode it into the (in-memory-only) grid cache.
    private let onPhotoThumbnail: @Sendable (CompotePhotoThumbnail) -> Void
    /// An inbound `SmsConversationList` (phone → Mac, PROTOCOL.md §8.9): one page of conversation
    /// summaries. Delivered off-main; the app hops to the main actor to feed the messages model.
    /// SMS previews/addresses are NEVER logged here.
    private let onSmsConversationList: @Sendable (CompoteSmsConversationList) -> Void
    /// An inbound `SmsThread` (phone → Mac): one page of a thread's messages. Bodies are NEVER logged.
    private let onSmsThread: @Sendable (CompoteSmsThread) -> Void
    /// An inbound `SmsSendResult` (phone → Mac): the outcome of an `SmsSendRequest`, correlated by
    /// `client_ref`. Delivered off-main; the app hops to the main actor to resolve the optimistic bubble.
    private let onSmsSendResult: @Sendable (CompoteSmsSendResult) -> Void
    /// An inbound `SmsIncoming` (phone → Mac): a live new SMS pushed by the phone. Bodies/addresses are
    /// NEVER logged here.
    private let onSmsIncoming: @Sendable (CompoteSmsIncoming) -> Void
    /// An inbound `ContactsList` (phone → Mac, PROTOCOL.md §8.10): one page of contact summaries.
    /// Delivered off-main; the app hops to the main actor to feed the contacts model. Contact names/
    /// numbers/emails are NEVER logged here.
    private let onContactsList: @Sendable (CompoteContactsList) -> Void
    /// An inbound `ContactDetail` (phone → Mac): the full detail for a requested contact. Delivered
    /// off-main; contact PII is NEVER logged here.
    private let onContactDetail: @Sendable (CompoteContactDetail) -> Void
    private let onDrop: @Sendable () -> Void

    private let lock = NSLock()
    /// Every outbound frame is written here, one at a time and in order, so two writers can never
    /// interleave bytes on the shared transport. A write blocks while the link is stalled.
    private let writeQueue = DispatchQueue(label: "app.compote.livesession.write", qos: .userInitiated)
    private var ended = false
    private var droppedOnce = false
    private var readThread: Thread?
    private var heartbeat: DispatchSourceTimer?
    private var idleTimer: DispatchSourceTimer?

    /// Heartbeat cadence — a `Ping` write every `heartbeatInterval` keeps the channel warm and turns
    /// a dead peer into a prompt write error (→ drop) rather than waiting on the read idle timeout.
    private static let heartbeatInterval: TimeInterval = 25

    /// Read idle-deadline (P1-2 liveness hardening): if NO frame — heartbeat `Ping` or data — arrives
    /// within this window the link is treated as DEAD (a half-open Wi-Fi drop with no TCP RST) and
    /// dropped → offline. ~2.4× the 25 s heartbeat, so a live-but-quiet peer (which pings every 25 s,
    /// both directions post P1-2) never false-trips, but a genuine half-open drop surfaces in ≤60 s
    /// instead of waiting minutes on the transport's 130 s pairing frame timeout.
    static let idleDeadline: TimeInterval = 60

    /// The idle-deadline this instance enforces (injectable so a unit test can drive a short one).
    private let idleDeadlineInterval: TimeInterval

    /// Creates and immediately starts the session. `sendHeartbeat` is disabled by the in-memory
    /// self-test (its pipe has no reader to drain writes).
    init(channel: LiveChannel,
         sendHeartbeat: Bool = true,
         idleDeadline: TimeInterval = LiveSession.idleDeadline,
         onBattery: @escaping @Sendable (BatteryReading) -> Void,
         onCapabilities: @escaping @Sendable (Set<String>) -> Void = { _ in },
         onNotification: @escaping @Sendable (MirroredNotification) -> Void = { _ in },
         onNotificationRemoved: @escaping @Sendable (String) -> Void = { _ in },
         onClipboard: @escaping @Sendable (String, Int64) -> Void = { _, _ in },
         onFileFrame: @escaping @Sendable (CompoteEnvelope) -> Void = { _ in },
         onPhotoListing: @escaping @Sendable (CompotePhotoListing) -> Void = { _ in },
         onPhotoThumbnail: @escaping @Sendable (CompotePhotoThumbnail) -> Void = { _ in },
         onSmsConversationList: @escaping @Sendable (CompoteSmsConversationList) -> Void = { _ in },
         onSmsThread: @escaping @Sendable (CompoteSmsThread) -> Void = { _ in },
         onSmsSendResult: @escaping @Sendable (CompoteSmsSendResult) -> Void = { _ in },
         onSmsIncoming: @escaping @Sendable (CompoteSmsIncoming) -> Void = { _ in },
         onContactsList: @escaping @Sendable (CompoteContactsList) -> Void = { _ in },
         onContactDetail: @escaping @Sendable (CompoteContactDetail) -> Void = { _ in },
         onDrop: @escaping @Sendable () -> Void) {
        self.channel = channel
        self.idleDeadlineInterval = idleDeadline
        self.onBattery = onBattery
        self.onCapabilities = onCapabilities
        self.onNotification = onNotification
        self.onNotificationRemoved = onNotificationRemoved
        self.onClipboard = onClipboard
        self.onFileFrame = onFileFrame
        self.onPhotoListing = onPhotoListing
        self.onPhotoThumbnail = onPhotoThumbnail
        self.onSmsConversationList = onSmsConversationList
        self.onSmsThread = onSmsThread
        self.onSmsSendResult = onSmsSendResult
        self.onSmsIncoming = onSmsIncoming
        self.onContactsList = onContactsList
        self.onContactDetail = onContactDetail
        self.onDrop = onDrop
        start(sendHeartbeat: sendHeartbeat)
    }

    private func start(sendHeartbeat: Bool) {
        // Fast-path liveness: transport-level failure/cancel surfaces here well before a read timeout.
        channel.connection?.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.drop()
            default: break
            }
        }

        // Read idle-deadline watchdog: armed before the read loop starts so a peer that goes silent
        // immediately (half-open drop) is bounded to `idleDeadlineInterval`, not the 130 s frame timeout.
        startIdleWatchdog()

        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "app.compote.livesession.read"
        thread.stackSize = 512 * 1024
        lock.lock(); readThread = thread; lock.unlock()
        thread.start()

        if sendHeartbeat { startHeartbeat() }
    }

    /// Arms the read idle-deadline. If it elapses with no received frame the peer is presumed gone
    /// (half-open link) → `drop()`. Every received frame reschedules it via `resetIdleWatchdog()`.
    private func startIdleWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.compote.livesession.idle"))
        timer.setEventHandler { [weak self] in self?.drop() }
        lock.lock(); idleTimer = timer; lock.unlock()
        timer.schedule(deadline: .now() + idleDeadlineInterval, repeating: .never)
        timer.resume()
    }

    /// Pushes the idle-deadline out by another full window — called on every received frame (heartbeat
    /// `Ping` or data), so a live link that keeps talking within the window never trips the watchdog.
    private func resetIdleWatchdog() {
        lock.lock(); let t = idleTimer; lock.unlock()
        t?.schedule(deadline: .now() + idleDeadlineInterval, repeating: .never)
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.compote.livesession.hb"))
        timer.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval)
        timer.setEventHandler { [weak self] in self?.sendPing() }
        lock.lock(); heartbeat = timer; lock.unlock()
        timer.resume()
    }

    private func sendPing() {
        if isEnded { return }
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        env.ping = CompotePing()
        // A dead peer / broken socket surfaces as a write failure → drop → paired-offline.
        if !send(env) { drop() }
    }

    /// Sends an advisory `CapabilityRequest` (PROTOCOL.md §8.4): "please enable X on your phone". The
    /// phone still requires the user to grant it; the authoritative result is the phone's next
    /// `CapabilityUpdate`. A no-op once the session has ended; a write failure is left to the heartbeat
    /// / read loop to surface as a drop (so a transient ask never itself tears the session down).
    func requestCapability(_ capability: String) {
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        var req = CompoteCapabilityRequest()
        req.capability = capability
        env.capabilityRequest = req
        post(env)
    }

    /// Sends a `NotificationAction{key, DISMISS}` (PROTOCOL.md — Mac → phone): the user dismissed a
    /// mirrored notification on the Mac (swipe-away or the in-app Dismiss control), so ask the phone
    /// to cancel the original. A no-op once ended; a write failure is left to the heartbeat / read
    /// loop to surface as a drop (a transient dismiss never itself tears the session down).
    func dismissNotification(key: String) {
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        var action = CompoteNotificationAction()
        action.key = key
        action.action = .dismiss
        env.notificationAction = action
        post(env)
    }

    /// Sends a `Clipboard{text, at_ms}` (PROTOCOL.md §8.6 — Mac → phone): the local pasteboard
    /// changed while the `clipboard` capability is live-enabled. Caller has already applied the
    /// size cap, non-empty + loop guards. Text is NEVER logged. A no-op once ended; a write failure
    /// is left to the heartbeat / read loop to surface as a drop (a transient copy never itself
    /// tears the session down).
    func sendClipboard(text: String, atMs: Int64) {
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        var clip = CompoteClipboard()
        clip.text = text
        clip.atMs = atMs
        env.clipboard = clip
        post(env)
    }

    /// Sends a photos-plugin request frame (PROTOCOL.md §8.8 — Mac → phone): `PhotoLibraryRequest`
    /// (browse a page), `PhotoThumbnailRequest` (visible cells), or `PhotoDownloadRequest` (fetch an
    /// original — answered by the phone with a `FileOffer` over the existing §8.7 engine). The caller
    /// has already gated on the live `photos` capability. Photo names/ids are NEVER logged. A no-op
    /// once ended; a write failure is left to the heartbeat / read loop to surface as a drop (a
    /// transient browse/tap never itself tears the session down).
    func sendPhotoRequest(_ env: CompoteEnvelope) {
        post(env)
    }

    /// Sends a messages-plugin request frame (PROTOCOL.md §8.9 — Mac → phone): `SmsConversationsRequest`
    /// (list), `SmsThreadRequest` (open/page a thread), or `SmsSendRequest` (send a text). The caller
    /// has already gated on the live `messages` capability. SMS bodies/addresses are NEVER logged. A
    /// no-op once ended; a write failure is left to the heartbeat / read loop to surface as a drop (a
    /// transient browse/send never itself tears the session down).
    func sendMessageRequest(_ env: CompoteEnvelope) {
        post(env)
    }

    /// Sends a contacts-plugin request frame (PROTOCOL.md §8.10 — Mac → phone): `ContactsRequest`
    /// (browse/search a page) or `ContactRequest` (full detail for one contact). The caller has already
    /// gated on the live `contacts` capability. Contact names/numbers/emails are NEVER logged. A no-op
    /// once ended; a write failure is left to the heartbeat / read loop to surface as a drop (a
    /// transient browse/search never itself tears the session down).
    func sendContactRequest(_ env: CompoteEnvelope) {
        post(env)
    }

    /// Serialized write of one file-transfer frame (PROTOCOL.md §8.7 — bidirectional), used by
    /// `FileTransferService` via the `FileFrameChannel` bridge so file chunks can never interleave
    /// mid-frame with a heartbeat ping. Throws on a dead session / transport failure so the engine
    /// unwinds (retaining a receive part for resume). File bytes are NEVER logged.
    func sendFileFrame(_ env: CompoteEnvelope) throws {
        if isEnded { throw FileTransferError.noSession }
        if !send(env) { throw FileTransferError.noSession }
    }

    /// Writes one frame and waits for it. Returns false on transport failure. Never on the main actor.
    private func send(_ env: CompoteEnvelope) -> Bool {
        writeQueue.sync { (try? channel.transport.writeFrame(env)) != nil }
    }

    /// Queues one frame without waiting, for the requests made on the main actor. Dropped once ended;
    /// a write failure is left to the heartbeat / read loop to surface.
    private func post(_ env: CompoteEnvelope) {
        writeQueue.async { [self] in
            if !isEnded { try? channel.transport.writeFrame(env) }
        }
    }

    private func readLoop() {
        while true {
            if isEnded { return }
            let env: CompoteEnvelope?
            do {
                env = try channel.transport.readFrame()
            } catch {
                // Genuine transport error OR the read idle timeout (peer went silent) → treat as drop.
                drop()
                return
            }
            guard let env else { drop(); return }   // clean EOF at a frame boundary
            resetIdleWatchdog()                      // a frame arrived → the link is alive
            route(env)
        }
    }

    /// Routes one received envelope. `Battery` and the live `CapabilityUpdate` are acted on; every
    /// other body (including unknown/future ones, which decode to `nil`) is ignored so the loop stays
    /// forward-compatible. Exposed for the self-test.
    func route(_ env: CompoteEnvelope) {
        switch env.body {
        case .battery(let b):
            onBattery(BatteryReading(level: Int(min(b.level, 100)), charging: b.charging, low: b.low))
        case .capabilityUpdate(let u):
            // The phone's authoritative live-enabled set (PROTOCOL.md §8.3) — supersedes handshake caps.
            onCapabilities(Set(u.capabilities))
        case .notification(let n):
            // A posted/updated phone notification. `posted_at_ms` may be unset → use arrival time.
            let time = n.postedAtMs > 0
                ? Date(timeIntervalSince1970: Double(n.postedAtMs) / 1000)
                : Date()
            onNotification(MirroredNotification(key: n.key, app: n.appName,
                                                title: n.title, text: n.text, time: time))
        case .notificationRemoved(let r):
            onNotificationRemoved(r.key)
        case .clipboard(let c):
            // Phone → Mac clipboard. Apply on the main actor at the call site; loop-prevention
            // (record as last-applied + advance the poller baseline) lives in `ClipboardSync`.
            onClipboard(c.text, c.atMs)
        case .fileOffer, .fileAccept, .fileChunk, .fileComplete, .fileCancel:
            // File-transfer frames (PROTOCOL.md §8.7): forward IN ARRIVAL ORDER to the file service's
            // bridge channel. Gating on the `files` capability + destination/size policy lives there.
            // NOTE: a photo download (§8.8) is answered by a `FileOffer` and rides THIS same path — no
            // photos-specific receive body exists (the file engine is reused verbatim).
            onFileFrame(env)
        case .photoListing(let listing):
            // One page of the phone's library metadata (§8.8). Feed the gallery grid model off-main;
            // gating on the `photos` capability lives there. Photo names/ids are never logged.
            onPhotoListing(listing)
        case .photoThumbnail(let thumb):
            // One downscaled JPEG for a requested grid cell (§8.8). Decoded into the in-memory-only
            // cache by the gallery model (never persisted to disk).
            onPhotoThumbnail(thumb)
        case .smsConversationList(let list):
            // One page of conversation summaries (§8.9). Feed the messages model off-main; gating on
            // the `messages` capability lives there. Previews/addresses are never logged.
            onSmsConversationList(list)
        case .smsThread(let thread):
            // One page of a thread's messages (§8.9). Bodies are never logged; held in memory only.
            onSmsThread(thread)
        case .smsSendResult(let result):
            // Outcome of an SmsSendRequest (§8.9), correlated by client_ref to the optimistic bubble.
            onSmsSendResult(result)
        case .smsIncoming(let incoming):
            // A live new SMS pushed by the phone (§8.9). Appended to the open thread + bumps the list.
            onSmsIncoming(incoming)
        case .contactsList(let list):
            // One page of contact summaries (§8.10). Feed the contacts model off-main; gating on the
            // `contacts` capability lives there. Names/numbers/emails are never logged.
            onContactsList(list)
        case .contactDetail(let detail):
            // Full detail for a requested contact (§8.10). Held in memory only; PII is never logged.
            onContactDetail(detail)
        default:
            break   // ping / identity / pairing / request / action / unknown — nothing to do here.
        }
    }

    private var isEnded: Bool { lock.lock(); defer { lock.unlock() }; return ended }

    /// True while the session has not yet ended/dropped. Exposed for the liveness self-test/unit tests.
    var isLive: Bool { !isEnded }

    /// UNEXPECTED drop: fires `onDrop` at most once, then tears down. Called on transport failure, EOF,
    /// read timeout, or a failed heartbeat write. If `droppedOnce` is already set — either by a prior
    /// drop OR by an INTENTIONAL `end()` (which arms the guard first) — this is a no-op, so an
    /// intentional teardown never masquerades as a drop.
    private func drop() {
        lock.lock()
        if droppedOnce { lock.unlock(); return }
        droppedOnce = true
        lock.unlock()
        onDrop()
        end()
    }

    /// Idempotent teardown: stop the heartbeat, cancel the socket (unblocking the read loop), and let
    /// the read thread unwind. No join (the thread exits on the next loop check / read error).
    ///
    /// This is INTENTIONAL teardown — user Disconnect/Forget/Quit, or a Wi-Fi→USB transport switch that
    /// ends the old session to adopt a new one. It is NOT an unexpected drop, so `onDrop` must NOT fire:
    /// cancelling the socket unblocks the read loop, whose `readFrame()` then throws/returns EOF and
    /// calls `drop()` — but with `droppedOnce` armed here FIRST, that `drop()` is a no-op. Only a genuine
    /// unexpected transport failure (peer gone / EOF / write error, with `end()` not yet called) reaches
    /// `drop()` with `droppedOnce == false` and fires `onDrop` exactly once → paired-offline.
    func end() {
        lock.lock()
        if ended { lock.unlock(); return }
        ended = true
        // Arm the drop guard BEFORE any teardown: an intentional end must never surface as an onDrop.
        // The read loop's imminent EOF/throw (from the cancel below) will hit `drop()` and no-op.
        droppedOnce = true
        let hb = heartbeat
        heartbeat = nil
        let idle = idleTimer
        idleTimer = nil
        lock.unlock()
        hb?.cancel()
        idle?.cancel()
        channel.connection?.stateUpdateHandler = { _ in }
        channel.connection?.cancel()
    }
}

/// `LiveSession` is the live outbound seam for file frames.
extension LiveSession: FileFrameSending {}

/// `LiveSession` is also the live outbound seam for photos-plugin request frames.
extension LiveSession: PhotoRequesting {}

/// `LiveSession` is also the live outbound seam for messages-plugin request frames.
extension LiveSession: MessageSending {}

/// `LiveSession` is also the live outbound seam for contacts-plugin request frames.
extension LiveSession: ContactRequesting {}
