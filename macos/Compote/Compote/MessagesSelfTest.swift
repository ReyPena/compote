#if DEBUG
import Foundation
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--messages-selftest`) verification of the Messages/SMS wiring added for the
/// Connected screen (PROTOCOL.md §8.9). No phone is scriptable here, so a fake `MessageSending`
/// captures the request frames the model emits, and an in-memory `FrameTransport` drives the real
/// `LiveSession.route`. Covers:
///   • conversations: `requestConversations` emits `SmsConversationsRequest{cursor:""}`; a list
///     populates the rows newest-first; nearing the end emits the next request with `next_cursor`; an
///     empty `next_cursor` stops paging;
///   • thread: opening emits `SmsThreadRequest{cursor:""}`; an `SmsThread` renders bubbles oldest-first
///     (newest at the bottom); scroll-up near the top emits an older page with the cursor and PREPENDS;
///   • send: composing emits an `SmsSendRequest` (client_ref minted); an `SmsSendResult{ok:true}`
///     flips the optimistic bubble sending→sent (adopting the real id); `{ok:false}`→failed; retry
///     re-emits reusing the client_ref;
///   • incoming: an `SmsIncoming` appends to the open thread and bumps/creates the conversation;
///   • gated OFF: with `messages` disabled the model is inert (no requests) and its state is cleared;
///   • routing: `LiveSession` routes inbound `SmsConversationList`/`SmsThread`/`SmsSendResult`/
///     `SmsIncoming` to its callbacks.
///
/// Compiled out of Release; never runs in a normal launch (mirrors `PhotoGallerySelfTest`). NEVER logs
/// message bodies or addresses.
enum MessagesSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--messages-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        conversationsAndPaging()
        threadAndOlderPage()
        sendCorrelation()
        incomingAppendsAndBumps()
        gatedOff()
        await liveRouting()
        NSLog("COMPOTE_MESSAGES_SELFTEST=DONE")
    }

    // MARK: - A) Conversations: first page → rows; paging requests next_cursor; empty cursor stops

    @MainActor private static func conversationsAndPaging() {
        let fake = FakeSender()
        let model = MessagesModel()
        model.attach(sender: fake)
        model.setEnabled(true)

        model.requestConversations()
        check("conv.first-page-request",
              fake.conversationRequests.count == 1 && fake.conversationRequests.first?.cursor == "")

        model.applyConversationList(list(ids: (0..<40).map { "t\($0)" }, next: "cursor-1"))
        check("conv.rows-populated", model.conversations.count == 40)
        check("conv.newest-first-order",
              model.conversations.first?.threadID == "t0" && model.conversations.last?.threadID == "t39")

        // Nearing the end triggers the next page with the carried cursor.
        model.requestNextConversationsIfNeeded(reaching: model.conversations[35])
        check("conv.paging-request",
              fake.conversationRequests.count == 2 && fake.conversationRequests.last?.cursor == "cursor-1")

        model.applyConversationList(list(ids: (40..<50).map { "t\($0)" }, next: ""))
        check("conv.page-appended", model.conversations.count == 50)

        // Empty next_cursor ⇒ no more pages.
        let before = fake.conversationRequests.count
        model.requestNextConversationsIfNeeded(reaching: model.conversations.last!)
        check("conv.paging-stops", fake.conversationRequests.count == before)
    }

    // MARK: - B) Thread: open → bubbles oldest-first; older page prepends

    @MainActor private static func threadAndOlderPage() {
        let fake = FakeSender()
        let model = MessagesModel()
        model.attach(sender: fake)
        model.setEnabled(true)
        model.applyConversationList(list(ids: ["t-a"], next: ""))

        model.openThread(model.conversations[0])
        check("thread.open-request",
              fake.threadRequests.count == 1
              && fake.threadRequests.first?.threadID == "t-a"
              && fake.threadRequests.first?.cursor == "")

        // Wire delivers most-recent-first (m3, m2, m1) → displayed oldest-first (m1, m2, m3).
        model.applyThread(thread(threadID: "t-a", ids: ["m3", "m2", "m1"], next: "older-1"))
        check("thread.bubbles-count", model.messages.count == 3)
        check("thread.oldest-first",
              model.messages.first?.id == "m1" && model.messages.last?.id == "m3")

        // Scroll-up near the top emits the older page with the cursor.
        model.requestOlderIfNeeded(reaching: model.messages[0])
        check("thread.older-request",
              fake.threadRequests.count == 2 && fake.threadRequests.last?.cursor == "older-1")

        // Older page (still most-recent-first within the batch) PREPENDS ahead of m1.
        model.applyThread(thread(threadID: "t-a", ids: ["m0c", "m0b", "m0a"], next: ""))
        check("thread.older-prepended", model.messages.map(\.id) == ["m0a", "m0b", "m0c", "m1", "m2", "m3"])

        // Empty cursor ⇒ paging stops.
        let before = fake.threadRequests.count
        model.requestOlderIfNeeded(reaching: model.messages[0])
        check("thread.older-stops", fake.threadRequests.count == before)
    }

    // MARK: - C) Send: request emitted + client_ref correlated (sending→sent, →failed, retry)

    @MainActor private static func sendCorrelation() {
        let fake = FakeSender()
        let model = MessagesModel()
        model.attach(sender: fake)
        model.setEnabled(true)
        model.applyConversationList(list(ids: ["t-x"], next: ""))
        model.openThread(model.conversations[0])
        model.applyThread(thread(threadID: "t-x", ids: [], next: ""))

        // Compose → optimistic "sending" bubble + an SmsSendRequest carrying a fresh client_ref.
        guard let ref1 = model.send(body: "  hello there  ") else { return check("send.emitted", false) }
        check("send.request-emitted", fake.sendRequests.count == 1)
        check("send.client-ref-reflected", fake.sendRequests.first?.clientRef == ref1 && !ref1.isEmpty)
        check("send.body-trimmed", fake.sendRequests.first?.body == "hello there")
        check("send.optimistic-bubble",
              model.messages.last?.status == .sending && model.messages.last?.inbound == false)

        // Result ok ⇒ sending→sent, adopting the real id.
        model.applySendResult(result(clientRef: ref1, id: "srv-9", ok: true))
        check("send.sent", model.messages.last?.status == .sent && model.messages.last?.id == "srv-9")

        // A second send that fails ⇒ sending→failed.
        guard let ref2 = model.send(body: "second") else { return check("send.emitted-2", false) }
        model.applySendResult(result(clientRef: ref2, id: "", ok: false))
        let failed = model.messages.last
        check("send.failed", failed?.status == .failed)

        // Retry re-emits reusing the same client_ref and flips back to sending.
        if let failed { model.retry(failed) }
        check("send.retry-reuses-ref",
              fake.sendRequests.count == 3 && fake.sendRequests.last?.clientRef == ref2)
        check("send.retry-sending", model.messages.last?.status == .sending)

        // A result for an unknown client_ref is ignored (no spurious mutation).
        let countBefore = model.messages.count
        model.applySendResult(result(clientRef: "nope", id: "x", ok: true))
        check("send.unknown-ref-ignored", model.messages.count == countBefore)
    }

    // MARK: - D) Incoming: appends to open thread + bumps the conversation list

    @MainActor private static func incomingAppendsAndBumps() {
        let fake = FakeSender()
        let model = MessagesModel()
        model.attach(sender: fake)
        model.setEnabled(true)
        model.applyConversationList(list(ids: ["t-1", "t-2"], next: ""))
        model.openThread(model.conversations.first { $0.threadID == "t-1" }!)
        model.applyThread(thread(threadID: "t-1", ids: ["m1"], next: ""))

        // Incoming on the OPEN thread ⇒ appended, and its conversation moves to the front.
        model.applyIncoming(incoming(id: "in-1", threadID: "t-1", body: "yo"))
        check("incoming.appended-open", model.messages.last?.id == "in-1" && model.messages.last?.inbound == true)
        check("incoming.open-not-unread", model.conversations.first?.unreadCount == 0)

        // Incoming on a DIFFERENT thread ⇒ NOT appended to the open thread, list bumped + unread++.
        let openCountBefore = model.messages.count
        model.applyIncoming(incoming(id: "in-2", threadID: "t-2", body: "hey"))
        check("incoming.other-not-appended", model.messages.count == openCountBefore)
        check("incoming.other-bumped-front", model.conversations.first?.threadID == "t-2")
        check("incoming.other-unread", model.conversations.first?.unreadCount == 1)

        // A brand-new thread's incoming creates a conversation row.
        model.applyIncoming(incoming(id: "in-3", threadID: "t-new", body: "hi"))
        check("incoming.new-thread-created",
              model.conversations.first?.threadID == "t-new" && model.conversations.first?.unreadCount == 1)
    }

    // MARK: - E) Gated OFF: inert + state cleared

    @MainActor private static func gatedOff() {
        let fake = FakeSender()
        let model = MessagesModel()
        model.attach(sender: fake)
        model.setEnabled(true)
        model.applyConversationList(list(ids: ["a", "b"], next: "c"))
        model.openThread(model.conversations[0])
        model.applyThread(thread(threadID: "a", ids: ["m1"], next: ""))
        check("gated.populated-when-on", model.conversations.count == 2 && model.messages.count == 1)

        model.setEnabled(false)
        check("gated.cleared-on-disable",
              model.conversations.isEmpty && model.messages.isEmpty && model.openThreadID == nil)

        // Inert while off: no request of any kind escapes.
        let before = (fake.conversationRequests.count, fake.threadRequests.count, fake.sendRequests.count)
        model.requestConversations()
        model.openThread(threadID: "a")
        _ = model.send(body: "hi")
        check("gated.no-requests",
              (fake.conversationRequests.count, fake.threadRequests.count, fake.sendRequests.count) == before)

        // SF-2: a late inbound frame (queued before the toggle, applied after) must NOT re-materialize
        // any SMS state while the capability is off — all four appliers early-return on `!enabled`.
        model.applyConversationList(list(ids: ["late-a", "late-b"], next: "x"))
        model.applyThread(thread(threadID: "a", ids: ["late-m"], next: ""))
        model.applySendResult(result(clientRef: "late-ref", id: "srv-x", ok: true))
        model.applyIncoming(incoming(id: "late-in", threadID: "late-t", body: "2FA code 123456"))
        check("gated.late-frames-ignored",
              model.conversations.isEmpty && model.messages.isEmpty && model.openThreadID == nil)
    }

    // MARK: - F) LiveSession routes inbound SMS frames to its callbacks

    @MainActor private static func liveRouting() async {
        var listEnv = CompoteEnvelope(); listEnv.smsConversationList = list(ids: ["r0", "r1"], next: "")
        var threadEnv = CompoteEnvelope(); threadEnv.smsThread = thread(threadID: "r0", ids: ["a", "b"], next: "")
        var resultEnv = CompoteEnvelope(); resultEnv.smsSendResult = result(clientRef: "cr-1", id: "id-1", ok: true)
        var incomingEnv = CompoteEnvelope(); incomingEnv.smsIncoming = incoming(id: "in-9", threadID: "r0", body: "x")
        let transport = QueueFrameTransport(frames: [listEnv, threadEnv, resultEnv, incomingEnv])

        let gotList = Box<Int>()
        let gotThread = Box<Int>()
        let gotResult = Box<String>()
        let gotIncoming = Box<String>()
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { _ in },
            onSmsConversationList: { l in gotList.set(l.conversations.count) },
            onSmsThread: { t in gotThread.set(t.messages.count) },
            onSmsSendResult: { r in gotResult.set(r.clientRef) },
            onSmsIncoming: { i in gotIncoming.set(i.message.id) },
            onDrop: {})

        check("route.sms-conversation-list", await waitFor { gotList.get() == 2 })
        check("route.sms-thread", await waitFor { gotThread.get() == 2 })
        check("route.sms-send-result", await waitFor { gotResult.get() == "cr-1" })
        check("route.sms-incoming", await waitFor { gotIncoming.get() == "in-9" })
        session.end()
    }

    // MARK: - Fixtures

    private static func list(ids: [String], next: String) -> CompoteSmsConversationList {
        var l = CompoteSmsConversationList()
        l.conversations = ids.enumerated().map { idx, id in
            var c = CompoteSmsConversation()
            c.threadID = id; c.address = "+1555000\(idx)"; c.displayName = ""
            c.snippet = "preview"; c.dateMs = Int64(1_700_000_000_000 - idx); c.unreadCount = 0
            return c
        }
        l.nextCursor = next
        return l
    }

    private static func thread(threadID: String, ids: [String], next: String) -> CompoteSmsThread {
        var t = CompoteSmsThread()
        t.threadID = threadID
        t.messages = ids.enumerated().map { idx, id in
            var m = CompoteSmsMessage()
            m.id = id; m.threadID = threadID; m.inbound = (idx % 2 == 0)
            m.status = 0; m.dateMs = Int64(1_700_000_000_000 - idx); m.body = "msg"
            return m
        }
        t.nextCursor = next
        return t
    }

    private static func result(clientRef: String, id: String, ok: Bool) -> CompoteSmsSendResult {
        var r = CompoteSmsSendResult(); r.clientRef = clientRef; r.id = id; r.ok = ok
        return r
    }

    private static func incoming(id: String, threadID: String, body: String) -> CompoteSmsIncoming {
        var m = CompoteSmsMessage()
        m.id = id; m.threadID = threadID; m.inbound = true; m.status = 0
        m.dateMs = Int64(Date().timeIntervalSince1970 * 1000); m.body = body
        var i = CompoteSmsIncoming(); i.message = m
        return i
    }

    // MARK: - Fakes / harness

    private final class FakeSender: MessageSending, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var conversationRequests: [CompoteSmsConversationsRequest] = []
        private(set) var threadRequests: [CompoteSmsThreadRequest] = []
        private(set) var sendRequests: [CompoteSmsSendRequest] = []
        func sendMessageRequest(_ env: CompoteEnvelope) {
            lock.lock(); defer { lock.unlock() }
            switch env.body {
            case .smsConversationsRequest(let r): conversationRequests.append(r)
            case .smsThreadRequest(let r): threadRequests.append(r)
            case .smsSendRequest(let r): sendRequests.append(r)
            default: break
            }
        }
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var value: T?
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
        func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
    }

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_MESSAGES_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitFor(_ predicate: @escaping () -> Bool) async -> Bool {
        for _ in 0..<200 { if predicate() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return false
    }
}

/// In-memory `FrameTransport` for the self-test: returns preloaded frames in order, then blocks until
/// `close()` (so the session stays live for the routing assertions rather than tearing down on EOF).
private final class QueueFrameTransport: FrameTransport, @unchecked Sendable {
    private let cond = NSCondition()
    private var frames: [CompoteEnvelope]
    private var closed = false
    init(frames: [CompoteEnvelope]) { self.frames = frames }
    func writeFrame(_ env: CompoteEnvelope) throws {}
    func readFrame() throws -> CompoteEnvelope? {
        cond.lock(); defer { cond.unlock() }
        while frames.isEmpty { if closed { return nil }; cond.wait() }
        return frames.removeFirst()
    }
    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }
}
#endif
