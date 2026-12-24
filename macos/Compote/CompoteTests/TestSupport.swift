import Foundation
import XCTest
import CompoteProtocol
import CompoteTransport
@testable import Compote

// MARK: - Shared in-memory transports & fakes for the app-target XCTest suite.
//
// These port the private helper types that live inside the `--*-selftest` runners into a single
// reusable place so the XCTest cases can drive the SAME production `LiveSession` / `FileTransferService`
// / plugin-model seams the self-tests exercised, without a phone or a socket.

/// Thread-safe one-slot box (mirrors the self-tests' `Box<T>`), for values written off the main actor
/// on `LiveSession`'s read thread and read back from the test's main-actor body.
final class TestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    init(_ initial: T? = nil) { value = initial }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

/// Thread-safe boolean latch (mirrors the self-tests' `Flag`).
final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

/// Thread-safe counter (mirrors `ConnectedSelfTest.Counter`): asserts a callback fires an EXACT number
/// of times across the read thread + main actor.
final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// In-memory `FrameTransport` that returns preloaded frames in order. When `eofWhenDrained` is true a
/// drained queue reads as a clean EOF (`nil`); when false `readFrame` BLOCKS until `close()`, mirroring
/// a live socket that stays open so the session doesn't tear down before a write-path assertion.
final class QueueFrameTransport: FrameTransport, @unchecked Sendable {
    private let cond = NSCondition()
    private var frames: [CompoteEnvelope]
    private var writes: [CompoteEnvelope] = []
    private let eofWhenDrained: Bool
    private var closed = false

    init(frames: [CompoteEnvelope], eofWhenDrained: Bool = true) {
        self.frames = frames
        self.eofWhenDrained = eofWhenDrained
    }

    func writeFrame(_ env: CompoteEnvelope) throws {
        cond.lock(); defer { cond.unlock() }
        writes.append(env)
    }

    func readFrame() throws -> CompoteEnvelope? {
        cond.lock(); defer { cond.unlock() }
        while frames.isEmpty {
            if eofWhenDrained || closed { return nil }
            cond.wait()
        }
        return frames.removeFirst()
    }

    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }

    /// Enqueues a frame for a blocking (`eofWhenDrained: false`) transport after construction, so a test
    /// can drive a LiveSession that is already running (e.g. a post-connect CapabilityUpdate).
    func deliver(_ env: CompoteEnvelope) { cond.lock(); frames.append(env); cond.broadcast(); cond.unlock() }

    /// Count of frames written (any body) — for asserting a plugin seam emitted something.
    var writeCount: Int { cond.lock(); defer { cond.unlock() }; return writes.count }

    var writtenCapabilityRequests: [String] {
        cond.lock(); defer { cond.unlock() }
        return writes.compactMap { if case .capabilityRequest(let r) = $0.body { return r.capability }; return nil }
    }

    var writtenClipboards: [CompoteClipboard] {
        cond.lock(); defer { cond.unlock() }
        return writes.compactMap { if case .clipboard(let c) = $0.body { return c }; return nil }
    }

    var writtenNotificationActions: [CompoteNotificationAction] {
        cond.lock(); defer { cond.unlock() }
        return writes.compactMap { if case .notificationAction(let a) = $0.body { return a }; return nil }
    }
}

/// Records what would be posted, so no test touches the real Notification Center.
final class FakePresenter: NotificationPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var _presented: [String] = []
    private var _removed: [String] = []
    private var _removeAllMirroredCount = 0
    var onDismiss: (@Sendable (String) -> Void)?
    func requestAuthorization() {}
    func present(_ notification: MirroredNotification) { lock.lock(); _presented.append(notification.key); lock.unlock() }
    func remove(key: String) { lock.lock(); _removed.append(key); lock.unlock() }
    func removeAllMirrored() { lock.lock(); _removeAllMirroredCount += 1; lock.unlock() }
    var presented: [String] { lock.lock(); defer { lock.unlock() }; return _presented }
    var removed: [String] { lock.lock(); defer { lock.unlock() }; return _removed }
    var removeAllMirroredCount: Int { lock.lock(); defer { lock.unlock() }; return _removeAllMirroredCount }
}

/// Non-autoclosure boolean assertion — lets call sites pass `await waitUntil { … }` directly (the
/// `await` is evaluated to a `Bool` before the call, which `XCTAssertTrue`'s autoclosure disallows).
func expectTrue(_ value: Bool, _ message: String = "",
                file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(value, message, file: file, line: line)
}

// MARK: - Async polling helpers

/// Polls `predicate` up to ~4 s, returning true as soon as it holds. For asserting off-main effects
/// (LiveSession read-thread callbacks, file-engine threads) landed.
@MainActor
func waitUntil(_ predicate: @escaping () -> Bool, tries: Int = 200) async -> Bool {
    for _ in 0..<tries {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// Waits for a terminal phase box to be filled (file-transfer engines run off-main).
@MainActor
func waitTerminal(_ box: TestBox<FileTransferProgress.Phase>, tries: Int = 300) async -> Bool {
    for _ in 0..<tries {
        if box.get() != nil { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}
