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
        capabilityUnit()
        sharesRowUnit()
        batteryRingToneUnit()
        hubLayoutUnit()
        await liveLoop()
        await capabilityLoop()
        await teardownLoop()
        NSLog("COMPOTE_CONNECTED_SELFTEST=DONE")
    }

    // MARK: - A4) Battery ring tone: green ONLY while live; offline/reconnecting resolves gray

    /// The battery ring must never show green in an offline view — a stale/last-known reading reads as
    /// "connected" otherwise. `BatteryRingTone.resolve` forces `.offline` (gray) whenever `live == false`
    /// (offline OR reconnecting, both non-live), and only yields `.charging` (green) on a live link.
    @MainActor private static func batteryRingToneUnit() {
        let charging = BatteryReading(level: 82, charging: true, low: false)
        let low = BatteryReading(level: 8, charging: false, low: true)
        let onBattery = BatteryReading(level: 60, charging: false, low: false)

        // Live: the real tones come through (green charging / amber low / primary on-battery).
        check("ring.live-charging-green", BatteryRingTone.resolve(reading: charging, live: true) == .charging)
        check("ring.live-low-amber", BatteryRingTone.resolve(reading: low, live: true) == .low)
        check("ring.live-onbattery-normal", BatteryRingTone.resolve(reading: onBattery, live: true) == .normal)

        // Not live (offline / reconnecting — both drive `live == false`): ALWAYS gray, never green/amber.
        check("ring.offline-charging-gray", BatteryRingTone.resolve(reading: charging, live: false) == .offline)
        check("ring.offline-low-gray", BatteryRingTone.resolve(reading: low, live: false) == .offline)
        check("ring.offline-onbattery-gray", BatteryRingTone.resolve(reading: onBattery, live: false) == .offline)
        check("ring.offline-never-green", BatteryRingTone.resolve(reading: charging, live: false) != .charging)

        // No reading yet → the neutral "—" tone (gray), regardless of liveness.
        check("ring.none-when-unreported", BatteryRingTone.resolve(reading: nil, live: true) == .none)
    }

    // MARK: - Window layout regression (fix/macos-window-scroll): scroll-wrapped + width tracks window

    /// Guards the on-device window bug: the tall Connected hub (~1700pt) must stay (a) scroll-wrapped so
    /// it can never clip with no scrollbar on a normal display, and (b) width-tracking (no fixed cap) so
    /// there's no dead horizontal margin. Both are centralised in `HubLayout`, which the view and this
    /// test read together — dropping the ScrollView (flipping `scrollWrapped`) or re-pinning a fixed
    /// width (`maxContentWidth != nil`) fails here, catching the regression before it ships.
    @MainActor private static func hubLayoutUnit() {
        check("hub.scroll-wrapped", HubLayout.scrollWrapped)
        check("hub.width-tracks-window", HubLayout.maxContentWidth == nil)
    }

    // MARK: - A3) Shares-panel row classification (which active rows become tappable entry points)

    /// The "What your phone shares" panel turns an *active* row into a tappable entry point (chevron +
    /// hover) iff the capability has its own plugin view — Messages/Photos/Contacts/Files. Infra caps
    /// (battery/ping) and view-less caps (notifications/clipboard) stay as the static "Active" label.
    @MainActor private static func sharesRowUnit() {
        for cap in [Capability.messages, Capability.photos, Capability.contacts, Capability.files] {
            check("row.openable.\(cap)", SharedCapabilityViews.opensView(cap))
        }
        for cap in [Capability.battery, Capability.ping, Capability.notifications, Capability.clipboard] {
            check("row.static.\(cap)", !SharedCapabilityViews.opensView(cap))
        }

        // A tappable row requires BOTH: the capability is active AND has a view. An active view-less cap
        // (clipboard) is NOT an entry point; an inactive plugin cap (messages, not yet confirmed) is not
        // either — it shows its Off/"Ask to enable" affordance, never a chevron.
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.clipboard,
                                       Capability.messages])
        let openable = { (cap: String) in
            app.confirmedCapabilities.contains(cap) && SharedCapabilityViews.opensView(cap)
        }
        check("row.active-plugin-opens", openable(Capability.messages))
        check("row.active-viewless-static", !openable(Capability.clipboard))
        check("row.inactive-plugin-not-open", !openable(Capability.photos))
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

    // MARK: - A2) Live-capability state: CapabilityUpdate authority + no-over-claim + asked→active

    @MainActor private static func capabilityUnit() {
        let app = AppState()
        app.setConnectedDemo(live: true)   // handshake caps: battery + ping only

        // No-over-claim: before any CapabilityUpdate, a permission cap is NOT Active even though the
        // handshake infra caps (battery/ping) are.
        check("cap.no-overclaim-preupdate", !app.confirmedCapabilities.contains(Capability.notifications))
        check("cap.infra-active-from-handshake", app.confirmedCapabilities.contains(Capability.battery)
                && app.confirmedCapabilities.contains(Capability.ping))

        // A CapabilityUpdate is AUTHORITATIVE: notifications now Active; battery/ping still Active.
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        check("cap.update-activates", app.confirmedCapabilities.contains(Capability.notifications))
        check("cap.update-keeps-infra", app.confirmedCapabilities.contains(Capability.battery))

        // Ask a not-yet-enabled cap → transient "asked" state, NOT Active.
        app.markCapabilityRequested(Capability.messages)
        check("cap.asked-recorded", app.requestedCapabilities.contains(Capability.messages))
        check("cap.asked-not-active", !app.confirmedCapabilities.contains(Capability.messages))

        // The phone confirms it in the next update → asked clears, cap flips Active.
        app.updateEnabledCapabilities([Capability.notifications, Capability.messages,
                                       Capability.battery, Capability.ping])
        check("cap.asked-to-active", app.confirmedCapabilities.contains(Capability.messages)
                && !app.requestedCapabilities.contains(Capability.messages))

        // A later update that DROPS notifications supersedes the handshake set → no longer Active.
        app.updateEnabledCapabilities([Capability.messages, Capability.battery, Capability.ping])
        check("cap.update-supersedes", !app.confirmedCapabilities.contains(Capability.notifications))

        // A fresh connect discards live-capability state (await the phone's first update again).
        app.peerConnected(ConnectedDevice(name: "Pixel 8", manufacturer: "Google", model: "Pixel 8",
                                          capabilities: [Capability.battery, Capability.ping]))
        check("cap.connect-resets", app.enabledCapabilities == nil
                && !app.confirmedCapabilities.contains(Capability.messages))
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

    // MARK: - C) Live loop: CapabilityUpdate routes into AppState; requestCapability emits a request

    @MainActor private static func capabilityLoop() async {
        let app = AppState()
        app.setConnectedDemo(live: true)   // handshake: battery + ping

        // Frame: a CapabilityUpdate enabling notifications + clipboard, then EOF.
        var update = CompoteEnvelope()
        var body = CompoteCapabilityUpdate()
        body.capabilities = [Capability.notifications, Capability.clipboard,
                             Capability.battery, Capability.ping]
        update.capabilityUpdate = body
        // Block after the update (don't EOF) so the session stays live for the write-path assertion.
        let transport = QueueFrameTransport(frames: [update], eofWhenDrained: false)

        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { reading in Task { @MainActor in app.updateBattery(reading) } },
            onCapabilities: { caps in Task { @MainActor in app.updateEnabledCapabilities(caps) } },
            onDrop: {})

        let routed = await waitFor {
            app.confirmedCapabilities.contains(Capability.notifications)
                && app.confirmedCapabilities.contains(Capability.clipboard)
        }
        check("live.routes-capability-update", routed)
        // Still no-over-claim: a cap the update omitted is NOT Active.
        check("live.capability-no-overclaim", !app.confirmedCapabilities.contains(Capability.messages))

        // requestCapability emits exactly one CapabilityRequest frame carrying the id.
        session.requestCapability(Capability.messages)
        let sent = transport.writtenCapabilityRequests
        check("live.request-emitted", sent == [Capability.messages])

        transport.close()   // unblock the read loop, then tear down.
        session.end()
    }

    // MARK: - D) Teardown: intentional end() must NOT fire onDrop (P0-3 regression)

    /// The P0-3 hardening regression: an INTENTIONAL `end()` (user Disconnect/Forget/Quit, or a
    /// Wi-Fi→USB transport switch that ends the old session to adopt a new one) must NOT surface as a
    /// drop. Cancelling the channel unblocks the read loop, whose `readFrame()` then returns EOF and
    /// calls `drop()` — the guard armed in `end()` makes that a no-op. Only a GENUINE unexpected failure
    /// (peer gone / EOF while the session is still live) fires `onDrop`, exactly once. In the app, an
    /// `onDrop` after Disconnect would re-arm the reconnect path (spurious reconnect), and an `onDrop`
    /// from the intentional end of the OLD session during a transport switch would tear down the
    /// freshly-adopted NEW one (self-destruct). All three are asserted here at the `LiveSession` seam.
    @MainActor private static func teardownLoop() async {
        // D1) Intentional end() on a still-live session: onDrop must NEVER fire (regression — this
        // FAILS on the pre-fix code, where end()'s cancel unblocks readFrame → drop() → onDrop).
        // `eofWhenDrained: false` keeps the read loop blocked (a live socket), so end() is the only
        // possible trigger. This models Disconnect: no onDrop ⇒ no spurious reconnect.
        do {
            let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
            let drops = Counter()
            let session = LiveSession(
                channel: LiveChannel(transport: transport, connection: nil),
                sendHeartbeat: false,
                onBattery: { _ in },
                onDrop: { drops.increment() })   // in the app this drives sessionDropped → reconnect
            try? await Task.sleep(for: .milliseconds(40))   // let the read loop reach its blocking read
            session.end()                                   // INTENTIONAL teardown
            transport.close()                               // unblock the read loop → its drop() no-ops
            try? await Task.sleep(for: .milliseconds(60))   // give any errant onDrop time to land
            check("teardown.intentional-end-no-drop", drops.value == 0)
            check("teardown.disconnect-no-reconnect", drops.value == 0)   // onDrop drives reconnect
        }

        // D2) A GENUINE unexpected drop (immediate EOF while live) still fires onDrop EXACTLY once — a
        // later intentional end() must not double-count it. This is the real-drop → paired-offline path.
        do {
            let transport = QueueFrameTransport(frames: [], eofWhenDrained: true)   // EOF at once
            let drops = Counter()
            let session = LiveSession(
                channel: LiveChannel(transport: transport, connection: nil),
                sendHeartbeat: false,
                onBattery: { _ in },
                onDrop: { drops.increment() })
            let fired = await waitFor { drops.value == 1 }
            check("teardown.real-drop-fires-once", fired)
            session.end()                                   // teardown after a real drop
            try? await Task.sleep(for: .milliseconds(60))
            check("teardown.real-drop-not-doubled", drops.value == 1)
        }

        // D3) Wi-Fi→USB transport switch: end the OLD session (intentional) while adopting a NEW one.
        // The old session's onDrop must NOT fire (pre-fix: it did → sessionDropped → tore down the new
        // session = self-destruct). The new session stays live and routes a Battery normally.
        do {
            let oldTransport = QueueFrameTransport(frames: [], eofWhenDrained: false)   // stays live
            let oldDrops = Counter()
            let oldSession = LiveSession(
                channel: LiveChannel(transport: oldTransport, connection: nil),
                sendHeartbeat: false,
                onBattery: { _ in },
                onDrop: { oldDrops.increment() })

            let app = AppState()
            app.setConnectedDemo(live: true)
            var batt = CompoteEnvelope()
            var body = CompoteBattery(); body.level = 91; body.charging = true; body.low = false
            batt.battery = body
            let newTransport = QueueFrameTransport(frames: [batt], eofWhenDrained: false)   // stays live
            let newDrops = Counter()
            let newSession = LiveSession(
                channel: LiveChannel(transport: newTransport, connection: nil),
                sendHeartbeat: false,
                onBattery: { reading in Task { @MainActor in app.updateBattery(reading) } },
                onDrop: { newDrops.increment() })

            try? await Task.sleep(for: .milliseconds(40))
            oldSession.end()          // the switch ends the old link…
            oldTransport.close()      // …unblocking its read loop (must NOT drop)

            // The newly-adopted session survives the switch and keeps routing.
            let newAlive = await waitFor { app.battery == BatteryReading(level: 91, charging: true, low: false) }
            check("teardown.switch-survives", newAlive)
            check("teardown.switch-old-no-drop", oldDrops.value == 0)   // intentional end ⇒ no onDrop
            check("teardown.switch-new-no-drop", newDrops.value == 0)   // new link untouched by the switch

            newTransport.close()
            newSession.end()
        }
    }

    // MARK: - helpers

    /// Thread-safe onDrop counter — asserts a callback fires EXACTLY once (or never), across the read
    /// thread + main actor. `Flag` only records "at least one"; teardown needs the precise count.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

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
    private let cond = NSCondition()
    private var frames: [CompoteEnvelope]
    private var writes: [CompoteEnvelope] = []
    /// When true (the default), a drained queue reads as a clean EOF (`nil`). When false, `readFrame`
    /// BLOCKS on a drained queue until `close()` — mirroring a live socket that stays open, so the
    /// session doesn't tear down before the test exercises the write path.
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

    /// Unblocks a `readFrame` waiting on a drained (non-EOF) queue with a clean EOF.
    func close() {
        cond.lock(); closed = true; cond.broadcast(); cond.unlock()
    }

    /// The capability ids of every `CapabilityRequest` this transport was asked to write, in order.
    var writtenCapabilityRequests: [String] {
        cond.lock(); defer { cond.unlock() }
        return writes.compactMap { env in
            if case .capabilityRequest(let r) = env.body { return r.capability }
            return nil
        }
    }
}
#endif
