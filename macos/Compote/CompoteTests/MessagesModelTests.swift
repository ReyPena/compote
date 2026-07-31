import XCTest
import CompoteProtocol
@testable import Compote

/// Ports `MessagesSelfTest`: conversation paging, thread paging (older-prepends), send correlation
/// (sending→sent/failed/retry), live incoming append/bump, and the gated-off privacy clear + late-frame
/// drop. Drives the real `MessagesModel` through a fake `MessageSending` that captures request frames.
@MainActor
final class MessagesModelTests: XCTestCase {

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

    private func list(ids: [String], next: String) -> CompoteSmsConversationList {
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

    private func thread(threadID: String, ids: [String], next: String) -> CompoteSmsThread {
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

    private func result(clientRef: String, id: String, ok: Bool) -> CompoteSmsSendResult {
        var r = CompoteSmsSendResult(); r.clientRef = clientRef; r.id = id; r.ok = ok
        return r
    }

    private func incoming(id: String, threadID: String, body: String) -> CompoteSmsIncoming {
        var m = CompoteSmsMessage()
        m.id = id; m.threadID = threadID; m.inbound = true; m.status = 0
        m.dateMs = Int64(Date().timeIntervalSince1970 * 1000); m.body = body
        var i = CompoteSmsIncoming(); i.message = m
        return i
    }

    private func makeModel(_ fake: FakeSender) -> MessagesModel {
        let model = MessagesModel(); model.attach(sender: fake); model.setEnabled(true); return model
    }

    // MARK: - Conversations + paging

    func testConversationsFirstPageAndPaging() {
        let fake = FakeSender(); let model = makeModel(fake)

        model.requestConversations()
        XCTAssertEqual(fake.conversationRequests.count, 1)
        XCTAssertEqual(fake.conversationRequests.first?.cursor, "")

        model.applyConversationList(list(ids: (0..<40).map { "t\($0)" }, next: "cursor-1"))
        XCTAssertEqual(model.conversations.count, 40)
        XCTAssertEqual(model.conversations.first?.threadID, "t0")
        XCTAssertEqual(model.conversations.last?.threadID, "t39")

        model.requestNextConversationsIfNeeded(reaching: model.conversations[35])
        XCTAssertEqual(fake.conversationRequests.count, 2)
        XCTAssertEqual(fake.conversationRequests.last?.cursor, "cursor-1")

        model.applyConversationList(list(ids: (40..<50).map { "t\($0)" }, next: ""))
        XCTAssertEqual(model.conversations.count, 50)

        let before = fake.conversationRequests.count
        model.requestNextConversationsIfNeeded(reaching: model.conversations.last!)
        XCTAssertEqual(fake.conversationRequests.count, before, "empty next_cursor stops paging")
    }

    // MARK: - Thread + older page prepends

    func testThreadOpenAndOlderPagePrepends() {
        let fake = FakeSender(); let model = makeModel(fake)
        model.applyConversationList(list(ids: ["t-a"], next: ""))

        model.openThread(model.conversations[0])
        XCTAssertEqual(fake.threadRequests.count, 1)
        XCTAssertEqual(fake.threadRequests.first?.threadID, "t-a")
        XCTAssertEqual(fake.threadRequests.first?.cursor, "")

        model.applyThread(thread(threadID: "t-a", ids: ["m3", "m2", "m1"], next: "older-1"))
        XCTAssertEqual(model.messages.count, 3)
        XCTAssertEqual(model.messages.first?.id, "m1", "displayed oldest-first")
        XCTAssertEqual(model.messages.last?.id, "m3")

        model.requestOlderIfNeeded(reaching: model.messages[0])
        XCTAssertEqual(fake.threadRequests.count, 2)
        XCTAssertEqual(fake.threadRequests.last?.cursor, "older-1")

        model.applyThread(thread(threadID: "t-a", ids: ["m0c", "m0b", "m0a"], next: ""))
        XCTAssertEqual(model.messages.map(\.id), ["m0a", "m0b", "m0c", "m1", "m2", "m3"])

        let before = fake.threadRequests.count
        model.requestOlderIfNeeded(reaching: model.messages[0])
        XCTAssertEqual(fake.threadRequests.count, before, "empty cursor stops older paging")
    }

    // MARK: - Send correlation

    func testSendCorrelationSentFailedRetry() {
        let fake = FakeSender(); let model = makeModel(fake)
        model.applyConversationList(list(ids: ["t-x"], next: ""))
        model.openThread(model.conversations[0])
        model.applyThread(thread(threadID: "t-x", ids: [], next: ""))

        let ref1 = try? XCTUnwrap(model.send(body: "  hello there  "))
        XCTAssertEqual(fake.sendRequests.count, 1)
        XCTAssertEqual(fake.sendRequests.first?.clientRef, ref1)
        XCTAssertEqual(fake.sendRequests.first?.body, "hello there", "trimmed")
        XCTAssertEqual(model.messages.last?.status, .sending)
        XCTAssertEqual(model.messages.last?.inbound, false)

        model.applySendResult(result(clientRef: ref1 ?? "", id: "srv-9", ok: true))
        XCTAssertEqual(model.messages.last?.status, .sent)
        XCTAssertEqual(model.messages.last?.id, "srv-9")

        let ref2 = model.send(body: "second")
        model.applySendResult(result(clientRef: ref2 ?? "", id: "", ok: false))
        let failed = try? XCTUnwrap(model.messages.last)
        XCTAssertEqual(failed?.status, .failed)

        if let failed { model.retry(failed) }
        XCTAssertEqual(fake.sendRequests.count, 3)
        XCTAssertEqual(fake.sendRequests.last?.clientRef, ref2, "retry reuses client_ref")
        XCTAssertEqual(model.messages.last?.status, .sending)

        let countBefore = model.messages.count
        model.applySendResult(result(clientRef: "nope", id: "x", ok: true))
        XCTAssertEqual(model.messages.count, countBefore, "unknown client_ref ignored")
    }

    // MARK: - M-P2-1: an adopted send id is registered so a later echo is de-duped

    func testSendResultAdoptedIdDedupesLaterIncomingAndPage() {
        let fake = FakeSender(); let model = makeModel(fake)
        model.applyConversationList(list(ids: ["t-x"], next: ""))
        model.openThread(model.conversations[0])
        model.applyThread(thread(threadID: "t-x", ids: [], next: ""))

        let ref = model.send(body: "hi")
        XCTAssertEqual(model.messages.count, 1)
        model.applySendResult(result(clientRef: ref ?? "", id: "srv-42", ok: true))
        XCTAssertEqual(model.messages.last?.id, "srv-42")

        // The phone later echoes the SAME message back with its real id (live incoming). Pre-fix the
        // adopted id was absent from `messageIDs`, so this appended a duplicate bubble.
        model.applyIncoming(incoming(id: "srv-42", threadID: "t-x", body: "hi"))
        XCTAssertEqual(model.messages.count, 1, "adopted id de-dupes the echoed incoming")

        // A thread refresh carrying that same id must also be de-duped, not re-added.
        model.applyThread(thread(threadID: "t-x", ids: ["srv-42"], next: ""))
        XCTAssertEqual(model.messages.filter { $0.id == "srv-42" }.count, 1, "thread page de-dupes too")
    }

    // MARK: - Incoming append + bump

    func testIncomingAppendsToOpenThreadAndBumpsOthers() {
        let fake = FakeSender(); let model = makeModel(fake)
        model.applyConversationList(list(ids: ["t-1", "t-2"], next: ""))
        model.openThread(model.conversations.first { $0.threadID == "t-1" }!)
        model.applyThread(thread(threadID: "t-1", ids: ["m1"], next: ""))

        model.applyIncoming(incoming(id: "in-1", threadID: "t-1", body: "yo"))
        XCTAssertEqual(model.messages.last?.id, "in-1")
        XCTAssertEqual(model.messages.last?.inbound, true)
        XCTAssertEqual(model.conversations.first?.unreadCount, 0, "open thread not unread")

        let openCountBefore = model.messages.count
        model.applyIncoming(incoming(id: "in-2", threadID: "t-2", body: "hey"))
        XCTAssertEqual(model.messages.count, openCountBefore, "other thread not appended")
        XCTAssertEqual(model.conversations.first?.threadID, "t-2", "bumped to front")
        XCTAssertEqual(model.conversations.first?.unreadCount, 1)

        model.applyIncoming(incoming(id: "in-3", threadID: "t-new", body: "hi"))
        XCTAssertEqual(model.conversations.first?.threadID, "t-new")
        XCTAssertEqual(model.conversations.first?.unreadCount, 1)
    }

    // MARK: - Gated off: inert + cleared + late frames dropped

    func testGatedOffClearsStateAndIgnoresLateFrames() {
        let fake = FakeSender(); let model = makeModel(fake)
        model.applyConversationList(list(ids: ["a", "b"], next: "c"))
        model.openThread(model.conversations[0])
        model.applyThread(thread(threadID: "a", ids: ["m1"], next: ""))
        XCTAssertEqual(model.conversations.count, 2)
        XCTAssertEqual(model.messages.count, 1)

        model.setEnabled(false)
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertNil(model.openThreadID)

        let before = (fake.conversationRequests.count, fake.threadRequests.count, fake.sendRequests.count)
        model.requestConversations()
        model.openThread(threadID: "a")
        _ = model.send(body: "hi")
        XCTAssertEqual(fake.conversationRequests.count, before.0)
        XCTAssertEqual(fake.threadRequests.count, before.1)
        XCTAssertEqual(fake.sendRequests.count, before.2)

        model.applyConversationList(list(ids: ["late-a"], next: "x"))
        model.applyThread(thread(threadID: "a", ids: ["late-m"], next: ""))
        model.applySendResult(result(clientRef: "late-ref", id: "srv-x", ok: true))
        model.applyIncoming(incoming(id: "late-in", threadID: "late-t", body: "2FA code 123456"))
        XCTAssertTrue(model.conversations.isEmpty && model.messages.isEmpty && model.openThreadID == nil,
                      "late frames ignored while disabled (privacy)")
    }
}
