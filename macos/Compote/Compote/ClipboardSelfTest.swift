#if DEBUG
import Foundation
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--clipboard-selftest`) verification of the clipboard-sync plumbing (Task 2):
/// a local pasteboard change emits exactly one outbound `Clipboard`; an inbound apply sets the
/// pasteboard AND does NOT echo back (the critical loop guard); oversize / non-text / duplicate
/// changes are skipped; nothing flows once stopped (capability off); and the SAME `LiveSession`
/// send/route paths the production channel uses carry a `Clipboard` frame end-to-end.
///
/// Uses an injected fake pasteboard + fake sender so it runs headless with no real clipboard and no
/// socket. Compiled out of Release; never runs in a normal launch (mirrors `NotificationsSelfTest`).
enum ClipboardSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--clipboard-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        localChangeSendsOnce()
        inboundApplyDoesNotEcho()
        oversizeAndNonTextSkipped()
        duplicateSkipped()
        stoppedDoesNothing()
        await liveSessionRoundTrip()
        NSLog("COMPOTE_CLIPBOARD_SELFTEST=DONE")
    }

    // MARK: - A) Local change → exactly one outbound Clipboard

    @MainActor private static func localChangeSendsOnce() {
        let pb = FakePasteboard()
        let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb)
        sync.start(sender: sender)

        pb.simulateCopy("hello")   // user copies something locally
        sync.poll()
        check("local.sends-once", sender.sent.count == 1)
        check("local.sends-text", sender.sent.first?.text == "hello")

        // A poll with no further change must NOT re-send.
        sync.poll()
        check("local.no-resend-without-change", sender.sent.count == 1)
        sync.stop()
    }

    // MARK: - B) Inbound apply sets the pasteboard AND never echoes back (LOOP GUARD)

    @MainActor private static func inboundApplyDoesNotEcho() {
        let pb = FakePasteboard()
        let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb)
        sync.start(sender: sender)

        sync.apply(text: "from-phone")   // inbound Clipboard from the phone
        check("inbound.pasteboard-set", pb.string() == "from-phone")

        // The poller must observe the apply as "no change" and send NOTHING (no echo loop).
        sync.poll()
        check("inbound.no-echo", sender.sent.isEmpty)

        // An oversize inbound payload is NOT written to the pasteboard (same cap as outbound).
        sync.apply(text: String(repeating: "y", count: ClipboardSync.maxBytes + 1))
        check("skip.inbound-oversize", pb.string() == "from-phone")   // unchanged

        // And a genuine local change AFTER an apply still sends normally.
        pb.simulateCopy("local-after")
        sync.poll()
        check("inbound.local-after-apply-sends", sender.sent.count == 1 && sender.sent.first?.text == "local-after")
        sync.stop()
    }

    // MARK: - C) Oversize + non-text are skipped

    @MainActor private static func oversizeAndNonTextSkipped() {
        let pb = FakePasteboard()
        let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb)
        sync.start(sender: sender)

        pb.simulateCopy(String(repeating: "x", count: ClipboardSync.maxBytes + 1))
        sync.poll()
        check("skip.oversize", sender.sent.isEmpty)

        pb.simulateNonText()   // e.g. an image copied → string() is nil
        sync.poll()
        check("skip.non-text", sender.sent.isEmpty)

        pb.simulateCopy("")    // empty string → nothing to share
        sync.poll()
        check("skip.empty", sender.sent.isEmpty)
        sync.stop()
    }

    // MARK: - D) Duplicate value (== last sent) is not re-sent

    @MainActor private static func duplicateSkipped() {
        let pb = FakePasteboard()
        let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb)
        sync.start(sender: sender)

        pb.simulateCopy("dup")
        sync.poll()
        pb.simulateCopy("dup")   // copied again, identical text (changeCount bumped)
        sync.poll()
        check("dup.sent-once", sender.sent.count == 1)
        sync.stop()
    }

    // MARK: - E) Stopped (capability off) → poll does nothing

    @MainActor private static func stoppedDoesNothing() {
        let pb = FakePasteboard()
        let sender = FakeSender()
        let sync = ClipboardSync(pasteboard: pb)
        sync.start(sender: sender)
        sync.stop()   // capability turned off / disconnected

        pb.simulateCopy("while-off")
        sync.poll()
        check("off.no-send", sender.sent.isEmpty)
        check("off.inactive", !sync.isActive)
    }

    // MARK: - F) End-to-end over the real LiveSession send/route paths

    @MainActor private static func liveSessionRoundTrip() async {
        let transport = BlockingClipboardTransport()
        let pb = FakePasteboard()
        let sync = ClipboardSync(pasteboard: pb)

        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { _ in },
            onClipboard: { text, _ in Task { @MainActor in sync.apply(text: text) } },
            onDrop: {})

        // Outbound: a local change flows through LiveSession.sendClipboard → one Clipboard frame.
        sync.start(sender: session)
        pb.simulateCopy("out")
        sync.poll()
        let framed = await waitFor { transport.writtenClipboards.count == 1 }
        check("live.outbound-frame", framed && transport.writtenClipboards.first?.text == "out")

        // Inbound: route a Clipboard envelope → pasteboard set, and the poller does NOT echo it.
        var env = CompoteEnvelope()
        var clip = CompoteClipboard(); clip.text = "in"; clip.atMs = 123
        env.clipboard = clip
        session.route(env)
        let applied = await waitFor { pb.string() == "in" }
        check("live.inbound-applied", applied)
        sync.poll()
        check("live.inbound-no-echo", transport.writtenClipboards.count == 1)

        sync.stop()
        transport.close()
        session.end()
    }

    // MARK: - helpers

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_CLIPBOARD_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitFor(_ predicate: @escaping () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// In-memory `PasteboardAccess` fake. `setString` (an inbound apply) and `simulateCopy` (an external
/// local change) both bump the change counter, exactly like the real pasteboard.
private final class FakePasteboard: PasteboardAccess {
    private var _count = 0
    private var _string: String?

    var changeCount: Int { _count }
    func string() -> String? { _string }
    @discardableResult func setString(_ string: String) -> Int { _string = string; _count += 1; return _count }

    /// Simulate the user copying `text` in another app (external write).
    func simulateCopy(_ text: String) { _string = text; _count += 1 }
    /// Simulate copying non-text (image/file): the change counter bumps but there's no string.
    func simulateNonText() { _string = nil; _count += 1 }
}

/// Recording `ClipboardSending` fake — captures what would go on the wire. `@unchecked Sendable`:
/// touched only on the main actor in this test.
private final class FakeSender: ClipboardSending, @unchecked Sendable {
    private(set) var sent: [(text: String, atMs: Int64)] = []
    func sendClipboard(text: String, atMs: Int64) { sent.append((text, atMs)) }
}

/// Blocking in-memory transport that records written `Clipboard` frames (mirrors the notification
/// self-test's transport). Parks `readFrame` until `close()` so the session's read loop stays idle
/// while the test drives `route`/`sendClipboard` directly.
private final class BlockingClipboardTransport: FrameTransport, @unchecked Sendable {
    private let cond = NSCondition()
    private var writes: [CompoteEnvelope] = []
    private var closed = false

    func writeFrame(_ env: CompoteEnvelope) throws { cond.lock(); writes.append(env); cond.unlock() }
    func readFrame() throws -> CompoteEnvelope? {
        cond.lock(); defer { cond.unlock() }
        while !closed { cond.wait() }
        return nil
    }
    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }

    var writtenClipboards: [CompoteClipboard] {
        cond.lock(); defer { cond.unlock() }
        return writes.compactMap { if case .clipboard(let c) = $0.body { return c }; return nil }
    }
}
#endif
