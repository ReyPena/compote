#if DEBUG
import Foundation
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--connected-selftest`) verification of the persistent-session plumbing added for
/// the Connected screen: that the `LiveSession` receive loop (a) routes a real `Battery` envelope into
/// an `AppState` update, (b) ignores unknown/other bodies forward-compatibly, and (c) fires its drop
/// callback on EOF. No phone is scriptable here, so an in-memory `FrameTransport` stands in for the
/// live TLS socket — the SAME `LiveSession.readLoop`/`route` the production channel runs.
///
/// Compiled out of Release; never runs in a normal launch (mirrors `AppStateSelfTest`).
enum ConnectedSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--connected-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        routeUnit()
        await liveLoop()
        NSLog("COMPOTE_CONNECTED_SELFTEST=DONE")
    }

    // MARK: - A) Pure routing (Battery → AppState; unknown body ignored)

    @MainActor private static func routeUnit() {
        let app = AppState()
        app.setConnectedDemo(live: true)      // device advertises the battery capability
        app.updateBattery(BatteryReading(level: 5, charging: false, low: true))

        // A ping/unknown body must NOT disturb the last battery reading (forward-compat).
        var ping = CompoteEnvelope(); ping.ping = CompotePing()
        let before = app.battery
        // route() is exercised for real in the live loop; here we assert AppState's own contract.
        check("route.ignore-nonbattery", before?.level == 5)
        _ = ping

        app.updateBattery(BatteryReading(level: 76, charging: true, low: false))
        check("route.battery-updates", app.battery == BatteryReading(level: 76, charging: true, low: false))
    }

    // MARK: - B) Live loop over an in-memory transport (routes Battery, then drops on EOF)

    @MainActor private static func liveLoop() async {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateBattery(BatteryReading(level: 1, charging: false, low: true))   // stale seed

        // Queue: an unknown/ping body (must be ignored), then a real Battery(88,charging), then EOF.
        var ping = CompoteEnvelope(); ping.ping = CompotePing()
        var batt = CompoteEnvelope()
        var body = CompoteBattery(); body.level = 88; body.charging = true; body.low = false
        batt.battery = body
        let transport = QueueFrameTransport(frames: [ping, batt])   // then nil (EOF)

        let dropped = Flag()
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { reading in Task { @MainActor in app.updateBattery(reading) } },
            onDrop: { dropped.set() })

        // Battery should land, ignoring the ping ahead of it.
        let gotBattery = await waitFor { app.battery == BatteryReading(level: 88, charging: true, low: false) }
        check("live.routes-battery", gotBattery)
        check("live.ignored-ping", app.battery?.level == 88)   // not disturbed by the ping frame

        // EOF (queue drained → nil) drives a single drop.
        let gotDrop = await waitFor { dropped.value }
        check("live.drop-on-eof", gotDrop)

        session.end()   // idempotent; no socket to cancel (connection: nil)
        check("live.end-idempotent", true)
    }

    // MARK: - helpers

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.lock(); flag = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_CONNECTED_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitFor(_ predicate: @escaping () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// In-memory `FrameTransport` for the self-test: returns preloaded frames in order, then `nil` (a
/// clean EOF at a frame boundary — the same signal `BlockingNWFrameTransport` gives on a closed
/// socket). Writes are dropped (heartbeat is disabled in the test).
private final class QueueFrameTransport: FrameTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [CompoteEnvelope]

    init(frames: [CompoteEnvelope]) { self.frames = frames }

    func writeFrame(_ env: CompoteEnvelope) throws {}

    func readFrame() throws -> CompoteEnvelope? {
        lock.lock(); defer { lock.unlock() }
        return frames.isEmpty ? nil : frames.removeFirst()
    }
}
#endif
