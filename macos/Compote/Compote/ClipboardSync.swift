import Foundation
import AppKit
import Observation

/// Abstracts the system pasteboard so the sync mechanics stay testable headless (a self-test injects
/// a fake; production uses `SystemPasteboard` over `NSPasteboard.general`). Only plain text ever
/// crosses this boundary — never logged, never persisted beyond the live pasteboard.
protocol PasteboardAccess: AnyObject {
    /// Monotonic change counter — bumps on every write by anyone. Cheap to poll.
    var changeCount: Int { get }
    /// The current plain-string contents, or nil when the pasteboard holds no string (image/file →
    /// treated as non-text and skipped).
    func string() -> String?
    /// Writes `string` as the pasteboard's plain-text contents and returns the resulting
    /// `changeCount` (so the poller can adopt it as its baseline and not echo its own write).
    @discardableResult func setString(_ string: String) -> Int
}

/// Production `PasteboardAccess` over `NSPasteboard.general` (a private pasteboard under unit tests).
final class SystemPasteboard: PasteboardAccess {
    private let pasteboard: NSPasteboard = {
        #if DEBUG
        if AppSupport.isTestHost { return .withUniqueName() }
        #endif
        return .general
    }()
    var changeCount: Int { pasteboard.changeCount }
    func string() -> String? { pasteboard.string(forType: .string) }
    @discardableResult func setString(_ string: String) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        return pasteboard.changeCount
    }
}

/// The outbound seam `ClipboardSync` sends over (implemented by `LiveSession`). Injected as a fake in
/// the self-test to assert exactly what would go on the wire.
protocol ClipboardSending: AnyObject {
    func sendClipboard(text: String, atMs: Int64)
}

extension LiveSession: ClipboardSending {}

/// Bidirectional clipboard sync for macOS. ACTIVE only while a live session exists AND the phone has
/// the `clipboard` capability live-enabled — the owner (`OnboardingModel`) drives `start`/`stop` on
/// enable/disable/connect/disconnect, so no clipboard ever flows when the capability is off.
///
/// Outbound: poll `changeCount` on a short timer (and on app-active). On a real change, read the
/// string and — if it's non-empty text, within the size cap, and NOT the value we last sent-or-received
/// — send a `Clipboard{text, at_ms}`.
///
/// Inbound: `apply(text:)` writes the phone's text to the pasteboard, records it as `lastValue`, and
/// advances the poller's baseline to the resulting `changeCount` so the very next poll sees "no change"
/// and NEVER echoes it back. That single last-value / baseline pair is the whole loop guard.
///
/// PRIVACY: clipboard text is sensitive (passwords / 2FA / tokens). It is held only transiently for the
/// loop guard, never persisted, and NEVER logged.
@MainActor
@Observable
final class ClipboardSync {
    /// Soft size cap — skip anything larger than ~100 KB (UTF-8 bytes). Rich/huge payloads are out of
    /// scope for the text MVP.
    static let maxBytes = 100 * 1024

    /// Poll cadence. `NSPasteboard` offers no change notification, so a light timer is the idiom.
    static let pollInterval: TimeInterval = 0.7

    private let pasteboard: PasteboardAccess
    /// The active outbound channel while running; nil when stopped so a stray `poll()` no-ops (defense
    /// in depth on top of the owner's start/stop gating). Weak — `LiveSession` owns its own lifetime.
    private weak var sender: ClipboardSending?

    private var timer: Timer?
    private var appActiveObserver: NSObjectProtocol?

    /// The `changeCount` we've already accounted for. A poll only acts when the live count exceeds it.
    private var baselineChangeCount = 0

    /// The text we last SENT or last APPLIED-from-inbound. The loop guard: an identical value observed
    /// on the pasteboard is never (re)sent, so an inbound apply → poll can't bounce back out.
    private var lastValue: String?

    /// True between `start` and `stop` (drives the optional "Clipboard shared" UI hint).
    private(set) var isActive = false

    init(pasteboard: PasteboardAccess = SystemPasteboard()) {
        self.pasteboard = pasteboard
    }

    /// Belt-and-suspenders teardown: guarantee the run-loop timer + app-active observer are torn down
    /// even if the (app-lifetime) owner never calls `stop()`. `isolated deinit` runs on the main actor
    /// so it can safely touch the isolated timer/observer.
    isolated deinit { stop() }

    /// Begins syncing over `sender`. Adopts the CURRENT `changeCount` as the baseline so pre-existing
    /// clipboard content is not blasted out on connect — only genuinely new changes are shared.
    ///
    /// IDEMPOTENT on the SAME sender (M-P1-1): a repeated `start` for the sender we're already active on
    /// (e.g. every `CapabilityUpdate` re-advertise) is a no-op — it must NOT tear down + re-baseline,
    /// which would silently drop an outbound copy made since the last 700 ms poll AND wipe the inbound
    /// loop guard. Only an off→on edge or a genuinely NEW sender (a new session) re-baselines.
    func start(sender: ClipboardSending) {
        if isActive, self.sender === sender { return }   // same live session re-advertise → no-op
        stop()   // off→on or a new session: tear down any prior timer/observer before rebinding.
        self.sender = sender
        baselineChangeCount = pasteboard.changeCount
        isActive = true

        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer.tolerance = Self.pollInterval * 0.25
        self.timer = timer

        // Poll promptly when the app is brought to the foreground (the user just switched back after
        // copying elsewhere), for snappier sync between timer ticks.
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.poll() }
            }
    }

    /// Stops syncing: invalidate the timer, remove the observer, drop the sender. Clears the loop-guard
    /// value so a later re-connect starts clean (no cross-session clipboard leakage). No pasteboard
    /// mutation — the live system clipboard is left untouched.
    func stop() {
        timer?.invalidate()
        timer = nil
        if let observer = appActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appActiveObserver = nil
        }
        sender = nil
        lastValue = nil
        isActive = false
    }

    /// Inbound `Clipboard` from the phone: write it to the pasteboard, record it as `lastValue`, and
    /// advance the baseline to the resulting `changeCount`. Result: the next `poll()` observes no
    /// change and never echoes it back. Empty text is ignored (nothing to apply); oversize text is
    /// skipped with the SAME cap as outbound — defense against a buggy/foreign peer flooding the
    /// pasteboard.
    func apply(text: String) {
        guard !text.isEmpty, text.utf8.count <= Self.maxBytes else { return }
        let newCount = pasteboard.setString(text)
        lastValue = text
        baselineChangeCount = newCount
    }

    /// One poll tick. A no-op unless the pasteboard actually changed since we last looked. On a real
    /// change: advance the baseline (so we never re-process it), then send only if the contents are
    /// non-empty text, within the size cap, and differ from `lastValue` (loop guard). Non-text
    /// (image/file → nil string) and oversize payloads are skipped silently.
    func poll() {
        guard let sender else { return }
        let count = pasteboard.changeCount
        guard count != baselineChangeCount else { return }
        baselineChangeCount = count

        guard let text = pasteboard.string(), !text.isEmpty else { return }   // non-text / empty → skip
        guard text.utf8.count <= Self.maxBytes else { return }                // oversize → skip
        guard text != lastValue else { return }                               // loop guard → skip

        lastValue = text
        sender.sendClipboard(text: text, atMs: Int64(Date().timeIntervalSince1970 * 1000))
    }
}
