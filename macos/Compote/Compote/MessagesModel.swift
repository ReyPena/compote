import Foundation
import Observation
import CompoteProtocol

/// The outbound seam the messages/SMS request frames are written over — implemented by `LiveSession`
/// (which serializes them with heartbeat pings etc. on the shared transport). Injected as a fake in
/// the self-test. Fire-and-forget (advisory): a write failure is surfaced as a session drop by the
/// heartbeat / read loop, never thrown back into the UI.
protocol MessageSending: AnyObject {
    /// Serialized write of one messages request (`SmsConversationsRequest` / `SmsThreadRequest` /
    /// `SmsSendRequest`). A no-op once the session has ended.
    func sendMessageRequest(_ env: CompoteEnvelope)
}

/// Heuristic one-time-code / verification detection for the conversation-LIST snippet only (P2
/// privacy polish). The thread view still shows the full body — this only stops a 2FA code from
/// sitting in plain view in the list (and, by extension, anywhere the list is glanced at over a
/// shoulder). Deliberately simple + conservative: a keyword ("code"/"verification"/…) alongside a
/// short digit run, OR a very short digit-heavy body (e.g. "G-483920"). Pure + `nonisolated` so the
/// self-test can assert the branch without SwiftUI. NEVER logs the body.
enum SmsPrivacy {
    private static let keywords = [
        "code", "verification", "verify", "one-time", "one time", "otp", "passcode",
        "2fa", "authentication", "auth code", "security code",
    ]

    /// Whether `body` looks like a one-time code / verification message whose snippet should be masked.
    static func isLikelyOTP(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        let hasKeyword = keywords.contains { lower.contains($0) }
        // A 4–8 digit standalone run reads as a code (bounded so phone numbers / long ids don't trip it).
        let hasCodeRun = trimmed.range(of: "(^|[^0-9])[0-9]{4,8}([^0-9]|$)",
                                       options: .regularExpression) != nil
        if hasKeyword && hasCodeRun { return true }
        // A very short, digit-dominant body on its own (e.g. "483920" or "G-483920") is almost always a code.
        let digits = trimmed.filter(\.isNumber).count
        if trimmed.count <= 12, digits >= 4, Double(digits) / Double(trimmed.count) >= 0.5 { return true }
        return false
    }

    /// The list snippet to show: the real snippet, or a masked stand-in when it looks like a code.
    /// Keeps a keyword hint ("Verification code") when present so the row still reads meaningfully,
    /// else a neutral "••• code".
    static func listSnippet(_ snippet: String) -> String {
        guard isLikelyOTP(snippet) else { return snippet }
        let lower = snippet.lowercased()
        if lower.contains("verification") || lower.contains("verify") { return "Verification code" }
        if lower.contains("code") || lower.contains("otp") || lower.contains("passcode")
            || lower.contains("2fa") || lower.contains("authentication") { return "One-time code" }
        return "••• code"
    }
}

/// One conversation summary row — a UI projection of a wire `SmsConversation` (PROTOCOL.md §8.9).
/// `id` is the opaque phone-local `thread_id` (never a filesystem path, never logged). Held in MEMORY
/// ONLY — conversations are HIGHLY sensitive (SMS previews + 2FA codes) and are NEVER persisted.
struct SmsConversationRow: Identifiable, Equatable, Sendable {
    /// Opaque phone-local thread id — the id and the key used to open a thread / send.
    var id: String { threadID }
    let threadID: String
    /// The peer number / short code (may be empty). NEVER logged.
    let address: String
    /// Resolved contact name if `contacts` is granted, else empty. NEVER logged.
    let displayName: String
    /// Preview of the latest message body (may be empty). HIGHLY sensitive — NEVER logged.
    var snippet: String
    /// Timestamp of the latest message, epoch millis (the newest-first sort key).
    var dateMs: Int64
    /// Unread messages in this thread (0 if none).
    var unreadCount: Int32

    /// What the row shows as its title: the contact name if resolved, else the address, else a
    /// fallback. Clearly SMS (never an iMessage handle).
    var title: String {
        if !displayName.isEmpty { return displayName }
        if !address.isEmpty { return address }
        return "Unknown"
    }

    init(_ c: CompoteSmsConversation) {
        threadID = c.threadID
        address = c.address
        displayName = c.displayName
        snippet = c.snippet
        dateMs = c.dateMs
        unreadCount = c.unreadCount
    }

    /// Direct initializer used by `bumpConversation` (locally minting/refreshing a summary row
    /// for a just-sent or freshly-received thread) and by demo/self-test fixtures — no wire
    /// round-trip needed. Not DEBUG-gated: the production send/incoming paths depend on it.
    init(threadID: String, address: String = "", displayName: String = "", snippet: String = "",
         dateMs: Int64 = 0, unreadCount: Int32 = 0) {
        self.threadID = threadID; self.address = address; self.displayName = displayName
        self.snippet = snippet; self.dateMs = dateMs; self.unreadCount = unreadCount
    }
}

/// One chat bubble within an open thread — a UI projection of a wire `SmsMessage` (PROTOCOL.md §8.9),
/// or an optimistic outgoing bubble the Mac drew before the phone confirmed the send. Held in MEMORY
/// ONLY; `body` is HIGHLY sensitive and is NEVER logged / persisted.
struct SmsBubble: Identifiable, Equatable, Sendable {
    /// Delivery state: `received` inbound, or the outbound lifecycle (`sending` → `sent`/`failed`).
    enum Status: Sendable { case received, sending, sent, failed }

    /// The phone-local message id, or — for an optimistic bubble the Mac drew — the `client_ref` until
    /// the phone confirms a real id in the `SmsSendResult`.
    let id: String
    /// Mac-minted correlation token; non-empty for a bubble the Mac composed, so an `SmsSendResult` can
    /// find it. Empty for inbound / mirrored messages.
    let clientRef: String
    /// Message text (HIGHLY sensitive — NEVER logged).
    let body: String
    /// Message timestamp, epoch millis.
    let dateMs: Int64
    /// True iff inbound (left bubble); false iff outgoing (right bubble).
    let inbound: Bool
    /// Delivery status (drives the outgoing bubble's "sending…"/"failed" affordance).
    var status: Status

    init(_ m: CompoteSmsMessage) {
        id = m.id
        clientRef = ""
        body = m.body
        dateMs = m.dateMs
        inbound = m.inbound
        status = Self.status(m.status, inbound: m.inbound)
    }

    /// An optimistic outgoing bubble (pre-confirmation), keyed by its `client_ref`.
    init(optimisticClientRef ref: String, body: String, dateMs: Int64) {
        id = ref; clientRef = ref; self.body = body; self.dateMs = dateMs
        inbound = false; status = .sending
    }

    /// Maps a wire `status` int (0 received / 1 sending / 2 sent / 3 failed) to the UI enum. Inbound is
    /// always `received` regardless of the raw value.
    static func status(_ raw: Int32, inbound: Bool) -> Status {
        if inbound { return .received }
        switch raw { case 1: return .sending; case 3: return .failed; default: return .sent }
    }
}

/// The Mac Messages screen's in-memory model (PROTOCOL.md §8.9), gated by the live `messages`
/// capability. Owned by `OnboardingModel` (like `PhotoGalleryModel` / `FileTransferService`):
/// `attach`/`detach` bind it to the live session's outbound seam, `setEnabled` follows the phone's
/// `messages` capability, inbound `SmsConversationList`/`SmsThread`/`SmsSendResult`/`SmsIncoming`
/// frames are fed via `apply*`, and the view drives browsing (`requestConversations`, `openThread`,
/// paging, `send`).
///
/// PRIVACY: conversations, threads, and bodies live ONLY here, in memory — NEVER written to disk,
/// NEVER logged. Everything is cleared the instant the capability turns off / the session detaches.
/// `@MainActor @Observable`: the lists are UI-facing state; inbound frames are hopped to the main
/// actor at the `LiveSession` call site before they reach the `apply*` methods.
@MainActor
@Observable
final class MessagesModel {
    /// Conversations asked for per `SmsConversationsRequest` (the phone clamps as it sees fit).
    static let conversationPageLimit: Int32 = 40
    /// Messages asked for per `SmsThreadRequest` page.
    static let threadPageLimit: Int32 = 50
    /// Prefetch the next conversations page once a row within this many of the end appears.
    static let convPrefetchThreshold = 8
    /// Page older messages once a bubble within this many of the TOP appears (scroll-up).
    static let olderPrefetchThreshold = 8

    // MARK: Conversation list (in memory only)

    /// Conversations loaded so far, newest-first.
    private(set) var conversations: [SmsConversationRow] = []
    /// True while a conversations page request is in flight.
    private(set) var isLoadingConversations = false

    // MARK: Open thread (in memory only)

    /// The thread currently open, or nil when showing the list. Its bubbles are `messages`.
    private(set) var openThreadID: String?
    /// The open thread's bubbles, OLDEST-first (top → bottom, newest at the bottom like iMessage).
    private(set) var messages: [SmsBubble] = []
    /// True while a thread page request is in flight.
    private(set) var isLoadingThread = false

    /// Whether the phone currently shares messages — the screen is inert (no requests, no state) off.
    private(set) var enabled = false

    // MARK: internals

    private var convNextCursor = ""
    private var convHasMore = false
    private var convIDs: Set<String> = []

    private var threadNextCursor = ""
    private var threadHasMore = false
    private var messageIDs: Set<String> = []
    /// True while the in-flight thread request is for an OLDER page (prepend), vs. a fresh open.
    private var loadingOlder = false

    /// The live outbound seam while attached; weak — `LiveSession` owns its own lifetime.
    private weak var sender: MessageSending?

    init() {}

    // MARK: - Session binding (mirrors PhotoGalleryModel.attach/detach)

    /// Binds to a live session's outbound seam. Idempotent.
    func attach(sender: MessageSending) { self.sender = sender }

    /// Unbinds from the (dying) session and drops all in-memory state (privacy).
    func detach() { sender = nil; clearAll() }

    /// Follows the phone's live `messages` capability. Turning it off clears every conversation,
    /// thread, and body at once (privacy — nothing sensitive lingers for a disabled capability).
    func setEnabled(_ on: Bool) {
        enabled = on
        if !on { clearAll() }
    }

    // MARK: - Conversation list (Mac → phone)

    /// Opens / refreshes the Messages screen: discard any prior state and request the first page of
    /// conversations, newest-first. A no-op unless `messages` is live and a session is attached.
    func requestConversations() {
        guard enabled, let sender else { return }
        clearConversations()
        isLoadingConversations = true
        sender.sendMessageRequest(conversationsEnvelope(cursor: ""))
    }

    /// Infinite scroll: when a near-the-end row appears and more pages remain, request the next one
    /// with the current `next_cursor`. Idempotent while a page is already in flight.
    func requestNextConversationsIfNeeded(reaching row: SmsConversationRow) {
        guard enabled, let sender, convHasMore, !isLoadingConversations else { return }
        guard let idx = conversations.firstIndex(of: row),
              idx >= conversations.count - Self.convPrefetchThreshold else { return }
        isLoadingConversations = true
        sender.sendMessageRequest(conversationsEnvelope(cursor: convNextCursor))
    }

    // MARK: - Thread (Mac → phone)

    /// Opens a conversation: discard any prior thread and request its most-recent page. Clears the
    /// row's unread badge optimistically. A no-op unless enabled + attached.
    func openThread(_ conversation: SmsConversationRow) {
        openThread(threadID: conversation.threadID)
    }

    /// Opens a thread by id (the row may not be in the list yet — e.g. a freshly-arrived incoming).
    func openThread(threadID: String) {
        guard enabled, let sender else { return }
        openThreadID = threadID
        clearThread()
        isLoadingThread = true
        loadingOlder = false
        // Optimistically clear the unread badge on the opened conversation.
        if let idx = conversations.firstIndex(where: { $0.threadID == threadID }) {
            conversations[idx].unreadCount = 0
        }
        sender.sendMessageRequest(threadEnvelope(threadID: threadID, cursor: ""))
    }

    /// Back to the conversation list: forget the open thread's bubbles (privacy).
    func closeThread() {
        openThreadID = nil
        clearThread()
    }

    /// Page older messages when a near-the-TOP bubble appears (scroll-up) and older pages remain.
    func requestOlderIfNeeded(reaching bubble: SmsBubble) {
        guard enabled, let sender, threadHasMore, !isLoadingThread, let threadID = openThreadID else { return }
        guard let idx = messages.firstIndex(of: bubble), idx <= Self.olderPrefetchThreshold else { return }
        isLoadingThread = true
        loadingOlder = true
        sender.sendMessageRequest(threadEnvelope(threadID: threadID, cursor: threadNextCursor))
    }

    // MARK: - Compose + send (Mac → phone)

    /// Sends a text SMS in the open thread: draw an optimistic outgoing bubble ("sending"), bump the
    /// conversation, and emit an `SmsSendRequest` with a fresh `client_ref`. Returns the `client_ref`
    /// (so the self-test can correlate). Empty/whitespace bodies are ignored. A no-op unless enabled +
    /// attached + a thread is open. The body is NEVER logged.
    @discardableResult
    func send(body: String) -> String? {
        guard enabled, let sender, let threadID = openThreadID else { return nil }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clientRef = UUID().uuidString
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        messages.append(SmsBubble(optimisticClientRef: clientRef, body: trimmed, dateMs: now))
        bumpConversation(threadID: threadID, address: addressForThread(threadID),
                         snippet: trimmed, dateMs: now, incrementUnread: false)
        sender.sendMessageRequest(sendEnvelope(threadID: threadID, address: addressForThread(threadID),
                                               body: trimmed, clientRef: clientRef))
        return clientRef
    }

    /// Retries a failed outgoing bubble: flip it back to "sending" and re-emit the `SmsSendRequest`
    /// reusing its `client_ref` (so the answering result still correlates).
    func retry(_ bubble: SmsBubble) {
        guard enabled, let sender, let threadID = openThreadID,
              let idx = messages.firstIndex(where: { $0.id == bubble.id }),
              messages[idx].status == .failed, !messages[idx].clientRef.isEmpty else { return }
        messages[idx].status = .sending
        sender.sendMessageRequest(sendEnvelope(threadID: threadID, address: addressForThread(threadID),
                                               body: messages[idx].body, clientRef: messages[idx].clientRef))
    }

    // MARK: - Inbound (phone → Mac; hopped to the main actor by LiveSession)

    /// One page of conversation summaries: append (de-duped) newest-first and advance the cursor.
    func applyConversationList(_ list: CompoteSmsConversationList) {
        // Re-gate late frames: a page in flight when `messages` dropped (after `clearAll`) must NOT
        // re-materialize SMS bodies/addresses — drop it so nothing sensitive lingers while disabled.
        guard enabled else { return }
        isLoadingConversations = false
        for wire in list.conversations where !convIDs.contains(wire.threadID) {
            conversations.append(SmsConversationRow(wire))
            convIDs.insert(wire.threadID)
        }
        convNextCursor = list.nextCursor
        convHasMore = !list.nextCursor.isEmpty
    }

    /// One page of a thread's messages (most-recent-first on the wire). A fresh open REPLACES the
    /// bubbles; an older page (scroll-up) PREPENDS them. Displayed oldest-first (newest at the bottom).
    /// Ignores a page for a thread that is no longer open.
    func applyThread(_ thread: CompoteSmsThread) {
        // Re-gate late frames: a thread page arriving after the capability dropped must not resurrect bodies.
        guard enabled else { return }
        guard openThreadID == thread.threadID else { isLoadingThread = false; loadingOlder = false; return }
        isLoadingThread = false
        // Wire is most-recent-first → reverse to oldest-first for display; de-dupe by id.
        var page: [SmsBubble] = []
        for wire in thread.messages.reversed() where !wire.id.isEmpty && !messageIDs.contains(wire.id) {
            messageIDs.insert(wire.id)
            page.append(SmsBubble(wire))
        }
        if loadingOlder {
            messages.insert(contentsOf: page, at: 0)
        } else {
            messages = page + messages
        }
        threadNextCursor = thread.nextCursor
        threadHasMore = !thread.nextCursor.isEmpty
        loadingOlder = false
    }

    /// The phone's outcome for an `SmsSendRequest`: correlate by `client_ref` and flip the optimistic
    /// bubble sending → sent (adopting the real id) or → failed (offering a retry).
    func applySendResult(_ result: CompoteSmsSendResult) {
        // Re-gate late frames: a send-result arriving after the capability dropped must not touch state.
        guard enabled else { return }
        guard !result.clientRef.isEmpty,
              let idx = messages.firstIndex(where: { $0.clientRef == result.clientRef }) else { return }
        let old = messages[idx]
        if result.ok {
            let adoptedID = result.id.isEmpty ? old.id : result.id
            // M-P2-1: register the ADOPTED id so a later thread page / `SmsIncoming` carrying the
            // phone's real id is de-duped instead of appending a duplicate bubble.
            if !adoptedID.isEmpty { messageIDs.insert(adoptedID) }
            messages[idx] = SmsBubble(
                CompoteSmsMessage.with {
                    $0.id = adoptedID
                    $0.body = old.body
                    $0.dateMs = old.dateMs
                    $0.inbound = false
                    $0.status = 2   // sent
                })
        } else {
            messages[idx].status = .failed
        }
    }

    /// A live inbound SMS (phone → Mac): append it to the open thread if it matches, and bump the
    /// conversation list (moving the thread to the front + incrementing unread when not open).
    func applyIncoming(_ incoming: CompoteSmsIncoming) {
        // Re-gate late frames: an incoming SMS arriving after the capability dropped must not re-populate.
        guard enabled else { return }
        guard incoming.hasMessage else { return }
        let m = incoming.message
        let isOpen = (openThreadID == m.threadID)
        if isOpen, !m.id.isEmpty, !messageIDs.contains(m.id) {
            messageIDs.insert(m.id)
            messages.append(SmsBubble(m))
        }
        bumpConversation(threadID: m.threadID, address: m.address, snippet: m.body,
                         dateMs: m.dateMs, incrementUnread: !isOpen)
    }

    // MARK: - internals

    private func addressForThread(_ threadID: String) -> String {
        conversations.first { $0.threadID == threadID }?.address ?? ""
    }

    /// Updates (or inserts) a conversation summary and moves it to the front (most-recent-first).
    private func bumpConversation(threadID: String, address: String, snippet: String,
                                  dateMs: Int64, incrementUnread: Bool) {
        if let idx = conversations.firstIndex(where: { $0.threadID == threadID }) {
            var row = conversations[idx]
            row.snippet = snippet
            row.dateMs = dateMs
            if incrementUnread { row.unreadCount += 1 }
            conversations.remove(at: idx)
            conversations.insert(row, at: 0)
        } else {
            let row = SmsConversationRow(threadID: threadID, address: address, snippet: snippet,
                                         dateMs: dateMs, unreadCount: incrementUnread ? 1 : 0)
            // A brand-new thread only surfaces if we've loaded the list at least once (enabled).
            conversations.insert(row, at: 0)
            convIDs.insert(threadID)
        }
    }

    private func conversationsEnvelope(cursor: String) -> CompoteEnvelope {
        var req = CompoteSmsConversationsRequest()
        req.limit = Self.conversationPageLimit
        req.cursor = cursor
        var env = CompoteEnvelope(); env.protocolVersion = 1; env.smsConversationsRequest = req
        return env
    }

    private func threadEnvelope(threadID: String, cursor: String) -> CompoteEnvelope {
        var req = CompoteSmsThreadRequest()
        req.threadID = threadID
        req.limit = Self.threadPageLimit
        req.cursor = cursor
        var env = CompoteEnvelope(); env.protocolVersion = 1; env.smsThreadRequest = req
        return env
    }

    private func sendEnvelope(threadID: String, address: String, body: String,
                              clientRef: String) -> CompoteEnvelope {
        var req = CompoteSmsSendRequest()
        req.threadID = threadID
        req.address = address
        req.body = body
        req.clientRef = clientRef
        var env = CompoteEnvelope(); env.protocolVersion = 1; env.smsSendRequest = req
        return env
    }

    private func clearConversations() {
        conversations = []
        convIDs = []
        convNextCursor = ""
        convHasMore = false
        isLoadingConversations = false
    }

    private func clearThread() {
        messages = []
        messageIDs = []
        threadNextCursor = ""
        threadHasMore = false
        isLoadingThread = false
        loadingOlder = false
    }

    private func clearAll() {
        clearConversations()
        openThreadID = nil
        clearThread()
    }

    #if DEBUG
    /// Populates a representative Messages screen (a handful of conversations + one open thread with
    /// inbound/outbound bubbles) for snapshots / self-tests — no live phone required. `enabled` is left
    /// true so the screen renders.
    func setDemo() {
        enabled = true
        clearAll()
        enabled = true
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let fixtures: [(String, String, String, String, Int64, Int32)] = [
            ("t-alex", "+1 (415) 555-0142", "Alex Rivera", "Are we still on for lunch tomorrow?", now - 40_000, 2),
            ("t-bank", "728-39", "", "Your verification code is 481920. Do not share it.", now - 600_000, 1),
            ("t-mom", "+1 (415) 555-0199", "Mom", "Call me when you get a chance ❤️", now - 3_600_000, 0),
            ("t-delivery", "262-66", "", "Your package will arrive today by 5 PM.", now - 7_200_000, 0),
            ("t-jordan", "+1 (628) 555-0110", "Jordan Lee", "sounds good, see you then", now - 26_000_000, 0),
        ]
        conversations = fixtures.map {
            SmsConversationRow(threadID: $0.0, address: $0.1, displayName: $0.2,
                               snippet: $0.3, dateMs: $0.4, unreadCount: $0.5)
        }
        convIDs = Set(conversations.map(\.threadID))
        convHasMore = true

        openThreadID = "t-alex"
        let base = now - 5_400_000
        let demo: [(String, Bool, Int32, Int64, String)] = [
            ("m1", true, 0, base, "Hey! Are we still on for lunch tomorrow?"),
            ("m2", false, 2, base + 120_000, "Yeah! 12:30 at the usual spot?"),
            ("m3", true, 0, base + 240_000, "Perfect. I'll grab a table."),
            ("m4", false, 2, base + 360_000, "Great, see you then 🙌"),
            ("m5", true, 0, now - 40_000, "Are we still on for lunch tomorrow?"),
        ]
        messages = demo.map { row in
            SmsBubble(CompoteSmsMessage.with { m in
                m.id = row.0; m.threadID = "t-alex"; m.inbound = row.1
                m.status = row.2; m.dateMs = row.3; m.body = row.4
            })
        }
        // One optimistic outgoing bubble mid-send, to evidence the "sending" affordance.
        messages.append(SmsBubble(optimisticClientRef: "demo-ref", body: "On my way now!", dateMs: now))
        messageIDs = Set(messages.map(\.id))
        threadHasMore = true
    }
    #endif
}
