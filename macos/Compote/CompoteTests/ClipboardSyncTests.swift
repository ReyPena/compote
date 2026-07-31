import XCTest
import CompoteProtocol
import CompoteTransport
@testable import Compote

/// Ports `ClipboardSelfTest`: a local change emits exactly one outbound Clipboard; an inbound apply sets
/// the pasteboard and never echoes back (the loop guard); oversize / non-text / empty / duplicate are
/// skipped; a stopped sync is inert; and the end-to-end path over a real `LiveSession` send + route.
@MainActor
final class ClipboardSyncTests: XCTestCase {

    /// In-memory `PasteboardAccess` fake — both `setString` (inbound apply) and `simulateCopy` (external
    /// local change) bump the change counter like the real pasteboard.
    private final class FakePasteboard: PasteboardAccess {
        private var _count = 0
        private var _string: String?
        var changeCount: Int { _count }
        func string() -> String? { _string }
        @discardableResult func setString(_ string: String) -> Int { _string = string; _count += 1; return _count }
        func simulateCopy(_ text: String) { _string = text; _count += 1 }
        func simulateNonText() { _string = nil; _count += 1 }
    }

    private final class FakeSender: ClipboardSending, @unchecked Sendable {
        private(set) var sent: [(text: String, atMs: Int64)] = []
        func sendClipboard(text: String, atMs: Int64) { sent.append((text, atMs)) }
    }

    func testLocalChangeSendsOnce() {
        let pb = FakePasteboard(); let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: sender)

        pb.simulateCopy("hello"); sync.poll()
        XCTAssertEqual(sender.sent.count, 1)
        XCTAssertEqual(sender.sent.first?.text, "hello")

        sync.poll()   // no change
        XCTAssertEqual(sender.sent.count, 1, "no re-send without a change")
        sync.stop()
    }

    func testInboundApplyDoesNotEcho() {
        let pb = FakePasteboard(); let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: sender)

        sync.apply(text: "from-phone")
        XCTAssertEqual(pb.string(), "from-phone")
        sync.poll()
        XCTAssertTrue(sender.sent.isEmpty, "apply observed as no-change ⇒ no echo loop")

        sync.apply(text: String(repeating: "y", count: ClipboardSync.maxBytes + 1))
        XCTAssertEqual(pb.string(), "from-phone", "oversize inbound not written")

        pb.simulateCopy("local-after"); sync.poll()
        XCTAssertEqual(sender.sent.count, 1)
        XCTAssertEqual(sender.sent.first?.text, "local-after")
        sync.stop()
    }

    func testOversizeNonTextAndEmptySkipped() {
        let pb = FakePasteboard(); let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: sender)

        pb.simulateCopy(String(repeating: "x", count: ClipboardSync.maxBytes + 1)); sync.poll()
        XCTAssertTrue(sender.sent.isEmpty, "oversize skipped")
        pb.simulateNonText(); sync.poll()
        XCTAssertTrue(sender.sent.isEmpty, "non-text skipped")
        pb.simulateCopy(""); sync.poll()
        XCTAssertTrue(sender.sent.isEmpty, "empty skipped")
        sync.stop()
    }

    func testDuplicateNotResent() {
        let pb = FakePasteboard(); let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: sender)
        pb.simulateCopy("dup"); sync.poll()
        pb.simulateCopy("dup"); sync.poll()
        XCTAssertEqual(sender.sent.count, 1)
        sync.stop()
    }

    // MARK: - M-P1-1: re-advertise (repeated start with the SAME sender) must not re-baseline

    func testRestartSameSenderKeepsPendingCopyAndBaseline() {
        let pb = FakePasteboard(); let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: sender)

        // The user copies something new AFTER start but BEFORE the next 700 ms poll — an unsent copy.
        pb.simulateCopy("unsent-copy")
        // A CapabilityUpdate re-advertise re-invokes start with the SAME live session. Pre-fix this
        // tore down + re-adopted the current changeCount as the baseline → the pending copy was lost.
        sync.start(sender: sender)
        XCTAssertTrue(sender.sent.isEmpty, "no send happened yet")

        sync.poll()
        XCTAssertEqual(sender.sent.count, 1, "re-start with the same sender must not drop the pending copy")
        XCTAssertEqual(sender.sent.first?.text, "unsent-copy")
        sync.stop()
    }

    func testRestartSameSenderPreservesLoopGuard() {
        let pb = FakePasteboard(); let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: sender)

        sync.apply(text: "from-phone")             // inbound → lastValue + baseline armed
        sync.start(sender: sender)                 // a re-advertise must NOT wipe the loop guard
        pb.simulateCopy("from-phone")              // same text observed again on the pasteboard
        sync.poll()
        XCTAssertTrue(sender.sent.isEmpty, "loop guard survives the re-advertise ⇒ no echo back out")
        sync.stop()
    }

    func testRestartWithNewSenderRebaselines() {
        let pb = FakePasteboard(); let senderA = FakeSender(); let senderB = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: senderA)

        pb.simulateCopy("pre-existing-on-old-session")
        sync.start(sender: senderB)                // a genuinely NEW session re-baselines (no leak across)
        sync.poll()
        XCTAssertTrue(senderB.sent.isEmpty, "content from before the new session is not blasted out")
        pb.simulateCopy("fresh"); sync.poll()
        XCTAssertEqual(senderB.sent.map(\.text), ["fresh"])
        sync.stop()
    }

    func testStoppedIsInert() {
        let pb = FakePasteboard(); let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb); sync.start(sender: sender)
        sync.stop()
        pb.simulateCopy("while-off"); sync.poll()
        XCTAssertTrue(sender.sent.isEmpty)
        XCTAssertFalse(sync.isActive)
    }

    func testEndToEndOverLiveSession() async {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let pb = FakePasteboard()
        let sync = ClipboardSync(pasteboard: pb)
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil), sendHeartbeat: false,
            onBattery: { _ in },
            onClipboard: { text, _ in Task { @MainActor in sync.apply(text: text) } },
            onDrop: {})

        sync.start(sender: session)
        pb.simulateCopy("out"); sync.poll()
        let framed = await waitUntil { transport.writtenClipboards.first?.text == "out" }
        XCTAssertTrue(framed, "local change flows through LiveSession.sendClipboard")

        var env = CompoteEnvelope()
        var clip = CompoteClipboard(); clip.text = "in"; clip.atMs = 123
        env.clipboard = clip
        session.route(env)
        let applied = await waitUntil { pb.string() == "in" }
        XCTAssertTrue(applied)
        sync.poll()
        XCTAssertEqual(transport.writtenClipboards.count, 1, "applied inbound is not echoed back")

        sync.stop(); transport.close(); session.end()
    }
}
