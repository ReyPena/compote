import XCTest
import CompoteProtocol
import CompoteTransport
@testable import Compote

/// Ports `ConnectedSelfTest` (live loop + teardown) plus the per-plugin frame dispatch from the
/// Messages/Contacts/Photos self-tests: routing of Battery / CapabilityUpdate / SMS / contacts / photo
/// frames into the right callbacks, `requestCapability` write, and the P0-3 intentional-end-no-onDrop
/// guard (+ genuine-drop-fires-once, + Wi-Fi→USB switch survives).
@MainActor
final class LiveSessionTests: XCTestCase {

    private func channel(_ t: FrameTransport) -> LiveChannel { LiveChannel(transport: t, connection: nil) }

    // MARK: - Battery routing + EOF drop

    func testLiveLoopRoutesBatteryIgnoresPingThenDropsOnEOF() async {
        var ping = CompoteEnvelope(); ping.ping = CompotePing()
        var batt = CompoteEnvelope()
        var body = CompoteBattery(); body.level = 88; body.charging = true; body.low = false
        batt.battery = body
        let transport = QueueFrameTransport(frames: [ping, batt])   // then EOF

        let reading = TestBox<BatteryReading>()
        let dropped = TestFlag()
        let session = LiveSession(
            channel: channel(transport), sendHeartbeat: false,
            onBattery: { reading.set($0) }, onDrop: { dropped.set() })

        let gotBattery = await waitUntil { reading.get() == BatteryReading(level: 88, charging: true, low: false) }
        XCTAssertTrue(gotBattery, "battery routed, ping ignored")
        let gotDrop = await waitUntil { dropped.value }
        XCTAssertTrue(gotDrop, "clean EOF drives a drop")
        session.end()
    }

    func testBatteryLevelClampedTo100() async {
        var batt = CompoteEnvelope()
        var body = CompoteBattery(); body.level = 250; body.charging = false; body.low = false
        batt.battery = body
        let transport = QueueFrameTransport(frames: [batt], eofWhenDrained: false)
        let reading = TestBox<BatteryReading>()
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false,
                                  onBattery: { reading.set($0) }, onDrop: {})
        let clamped = await waitUntil { reading.get()?.level == 100 }
        XCTAssertTrue(clamped)
        transport.close(); session.end()
    }

    // MARK: - CapabilityUpdate routing + requestCapability write

    func testLiveLoopRoutesCapabilityUpdateAndEmitsRequest() async {
        var update = CompoteEnvelope()
        var body = CompoteCapabilityUpdate()
        body.capabilities = [Capability.notifications, Capability.clipboard, Capability.battery, Capability.ping]
        update.capabilityUpdate = body
        let transport = QueueFrameTransport(frames: [update], eofWhenDrained: false)

        let caps = TestBox<Set<String>>()
        let session = LiveSession(
            channel: channel(transport), sendHeartbeat: false,
            onBattery: { _ in }, onCapabilities: { caps.set($0) }, onDrop: {})

        let routed = await waitUntil {
            (caps.get() ?? []).isSuperset(of: [Capability.notifications, Capability.clipboard])
        }
        XCTAssertTrue(routed)

        session.requestCapability(Capability.messages)
        let sent = await waitUntil { transport.writtenCapabilityRequests == [Capability.messages] }
        XCTAssertTrue(sent)

        transport.close(); session.end()
    }

    // MARK: - Notification / clipboard routing

    func testRoutesNotificationAndRemovedAndClipboard() async {
        var post = CompoteEnvelope()
        var n = CompoteNotification()
        n.key = "abc"; n.appName = "Messages"; n.title = "Alex"; n.text = "hey"; n.postedAtMs = 1_700_000_000_000
        post.notification = n
        var removed = CompoteEnvelope()
        var r = CompoteNotificationRemoved(); r.key = "abc"; removed.notificationRemoved = r
        var clip = CompoteEnvelope()
        var c = CompoteClipboard(); c.text = "hello"; c.atMs = 7; clip.clipboard = c

        let transport = QueueFrameTransport(frames: [post, removed, clip], eofWhenDrained: false)
        let noted = TestBox<String>(); let removedKey = TestBox<String>(); let clipText = TestBox<String>()
        let session = LiveSession(
            channel: channel(transport), sendHeartbeat: false,
            onBattery: { _ in },
            onNotification: { noted.set($0.key) },
            onNotificationRemoved: { removedKey.set($0) },
            onClipboard: { text, _ in clipText.set(text) },
            onDrop: {})

        expectTrue(await waitUntil { noted.get() == "abc" })
        expectTrue(await waitUntil { removedKey.get() == "abc" })
        expectTrue(await waitUntil { clipText.get() == "hello" })
        transport.close(); session.end()
    }

    // MARK: - SMS / contacts / photo frame dispatch

    func testRoutesSmsFrames() async {
        var listEnv = CompoteEnvelope()
        var l = CompoteSmsConversationList()
        l.conversations = [CompoteSmsConversation(), CompoteSmsConversation()]
        listEnv.smsConversationList = l
        var threadEnv = CompoteEnvelope()
        var t = CompoteSmsThread(); t.messages = [CompoteSmsMessage(), CompoteSmsMessage()]
        threadEnv.smsThread = t
        var resultEnv = CompoteEnvelope()
        var res = CompoteSmsSendResult(); res.clientRef = "cr-1"; resultEnv.smsSendResult = res
        var incomingEnv = CompoteEnvelope()
        var inc = CompoteSmsIncoming(); var m = CompoteSmsMessage(); m.id = "in-9"; inc.message = m
        incomingEnv.smsIncoming = inc

        let transport = QueueFrameTransport(frames: [listEnv, threadEnv, resultEnv, incomingEnv], eofWhenDrained: false)
        let gotList = TestBox<Int>(); let gotThread = TestBox<Int>()
        let gotResult = TestBox<String>(); let gotIncoming = TestBox<String>()
        let session = LiveSession(
            channel: channel(transport), sendHeartbeat: false, onBattery: { _ in },
            onSmsConversationList: { gotList.set($0.conversations.count) },
            onSmsThread: { gotThread.set($0.messages.count) },
            onSmsSendResult: { gotResult.set($0.clientRef) },
            onSmsIncoming: { gotIncoming.set($0.message.id) },
            onDrop: {})

        expectTrue(await waitUntil { gotList.get() == 2 })
        expectTrue(await waitUntil { gotThread.get() == 2 })
        expectTrue(await waitUntil { gotResult.get() == "cr-1" })
        expectTrue(await waitUntil { gotIncoming.get() == "in-9" })
        transport.close(); session.end()
    }

    func testRoutesContactsAndPhotoFrames() async {
        var listEnv = CompoteEnvelope()
        var cl = CompoteContactsList(); cl.contacts = [CompoteContact(), CompoteContact()]
        listEnv.contactsList = cl
        var detailEnv = CompoteEnvelope()
        var cd = CompoteContactDetail(); var cc = CompoteContact(); cc.id = "c9"; cd.contact = cc
        detailEnv.contactDetail = cd
        var listingEnv = CompoteEnvelope()
        var pl = CompotePhotoListing(); pl.items = [CompotePhotoItem(), CompotePhotoItem()]
        listingEnv.photoListing = pl
        var thumbEnv = CompoteEnvelope()
        var th = CompotePhotoThumbnail(); th.id = "r0"; thumbEnv.photoThumbnail = th

        let transport = QueueFrameTransport(frames: [listEnv, detailEnv, listingEnv, thumbEnv], eofWhenDrained: false)
        let gotCList = TestBox<Int>(); let gotCDetail = TestBox<String>()
        let gotPList = TestBox<Int>(); let gotThumb = TestBox<String>()
        let session = LiveSession(
            channel: channel(transport), sendHeartbeat: false, onBattery: { _ in },
            onPhotoListing: { gotPList.set($0.items.count) },
            onPhotoThumbnail: { gotThumb.set($0.id) },
            onContactsList: { gotCList.set($0.contacts.count) },
            onContactDetail: { gotCDetail.set($0.contact.id) },
            onDrop: {})

        expectTrue(await waitUntil { gotCList.get() == 2 })
        expectTrue(await waitUntil { gotCDetail.get() == "c9" })
        expectTrue(await waitUntil { gotPList.get() == 2 })
        expectTrue(await waitUntil { gotThumb.get() == "r0" })
        transport.close(); session.end()
    }

    func testUnknownBodyIsIgnoredForwardCompatibly() async {
        var ping = CompoteEnvelope(); ping.ping = CompotePing()
        let transport = QueueFrameTransport(frames: [ping], eofWhenDrained: false)
        let anyCallback = TestFlag()
        let session = LiveSession(
            channel: channel(transport), sendHeartbeat: false,
            onBattery: { _ in anyCallback.set() },
            onCapabilities: { _ in anyCallback.set() },
            onDrop: {})
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(anyCallback.value, "ping/unknown body triggers no data callback")
        transport.close(); session.end()
    }

    // MARK: - Teardown guards (P0-3)

    func testIntentionalEndDoesNotFireOnDrop() async {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let drops = TestCounter()
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false,
                                  onBattery: { _ in }, onDrop: { drops.increment() })
        try? await Task.sleep(for: .milliseconds(40))
        session.end()          // intentional teardown
        transport.close()      // unblock read loop → its drop() must no-op
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(drops.value, 0, "intentional end must not surface as a drop (no spurious reconnect)")
    }

    func testGenuineDropFiresExactlyOnce() async {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: true)   // immediate EOF while live
        let drops = TestCounter()
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false,
                                  onBattery: { _ in }, onDrop: { drops.increment() })
        expectTrue(await waitUntil { drops.value == 1 })
        session.end()          // teardown after a real drop
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(drops.value, 1, "a later intentional end must not double-count")
    }

    func testTransportSwitchOldSessionEndsWithoutDroppingNew() async {
        let oldTransport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let oldDrops = TestCounter()
        let oldSession = LiveSession(channel: channel(oldTransport), sendHeartbeat: false,
                                     onBattery: { _ in }, onDrop: { oldDrops.increment() })

        var batt = CompoteEnvelope()
        var body = CompoteBattery(); body.level = 91; body.charging = true; body.low = false
        batt.battery = body
        let newTransport = QueueFrameTransport(frames: [batt], eofWhenDrained: false)
        let newDrops = TestCounter(); let reading = TestBox<BatteryReading>()
        let newSession = LiveSession(channel: channel(newTransport), sendHeartbeat: false,
                                     onBattery: { reading.set($0) }, onDrop: { newDrops.increment() })

        try? await Task.sleep(for: .milliseconds(40))
        oldSession.end(); oldTransport.close()

        let newAlive = await waitUntil { reading.get() == BatteryReading(level: 91, charging: true, low: false) }
        XCTAssertTrue(newAlive, "the newly-adopted session survives the switch")
        XCTAssertEqual(oldDrops.value, 0, "intentional end of the old link ⇒ no onDrop")
        XCTAssertEqual(newDrops.value, 0)
        newTransport.close(); newSession.end()
    }

    // MARK: - Read idle-deadline (P1-2 half-open liveness)

    /// A live-but-silent peer (half-open Wi-Fi drop, no TCP RST, no EOF) must be dropped once the read
    /// idle-deadline elapses — not left showing "Connected" until the 130 s frame timeout.
    func testReadIdleDeadlineFiresOnDropWithNoTraffic() async {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false) // blocks: no frame, no EOF
        let drops = TestCounter()
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false, idleDeadline: 0.3,
                                  onBattery: { _ in }, onDrop: { drops.increment() })
        let dropped = await waitUntil { drops.value == 1 }
        XCTAssertTrue(dropped, "no frame within the idle-deadline ⇒ half-open link ⇒ drop")
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(drops.value, 1, "the idle-deadline drop fires exactly once")
        transport.close(); session.end()
    }

    /// Frames arriving inside the idle window (heartbeats / data) keep the session live — a normal
    /// <deadline gap is NOT a drop.
    func testTrafficWithinIdleWindowKeepsSessionLive() async {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let drops = TestCounter()
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false, idleDeadline: 0.3,
                                  onBattery: { _ in }, onDrop: { drops.increment() })
        // Deliver a frame every 100 ms for ~600 ms — total span > the 300 ms deadline, but each frame
        // resets it, so the watchdog must never trip while traffic flows.
        for _ in 0..<6 {
            var ping = CompoteEnvelope(); ping.ping = CompotePing()
            transport.deliver(ping)
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(drops.value, 0, "traffic within the idle window keeps the link alive (no false drop)")
        XCTAssertTrue(session.isLive, "session still live while frames flow")
        transport.close(); session.end()
    }

    // MARK: - dismissNotification write

    func testDismissNotificationEmitsAction() async {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false,
                                  onBattery: { _ in }, onDrop: {})
        session.dismissNotification(key: "xyz")
        let ok = await waitUntil {
            let a = transport.writtenNotificationActions
            return a.count == 1 && a.first?.key == "xyz" && a.first?.action == .dismiss
        }
        XCTAssertTrue(ok)
        transport.close(); session.end()
    }

    // MARK: - Outbound plugin seams (PhotoRequesting / MessageSending / ContactRequesting / file / clipboard)

    func testOutboundSeamsWriteFrames() async {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false,
                                  onBattery: { _ in }, onDrop: {})

        var photoReq = CompoteEnvelope(); photoReq.photoLibraryRequest = CompotePhotoLibraryRequest()
        session.sendPhotoRequest(photoReq)
        var msgReq = CompoteEnvelope(); msgReq.smsConversationsRequest = CompoteSmsConversationsRequest()
        session.sendMessageRequest(msgReq)
        var contactReq = CompoteEnvelope(); contactReq.contactsRequest = CompoteContactsRequest()
        session.sendContactRequest(contactReq)
        session.sendClipboard(text: "hi", atMs: 1)
        var fileEnv = CompoteEnvelope(); fileEnv.fileChunk = CompoteFileChunk()
        XCTAssertNoThrow(try session.sendFileFrame(fileEnv))

        let wrote = await waitUntil { transport.writeCount >= 5 }
        expectTrue(wrote)
        XCTAssertEqual(transport.writtenClipboards.first?.text, "hi")
        transport.close(); session.end()
    }

    func testSeamsAreNoOpsAfterEndAndFileFrameThrows() {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false,
                                  onBattery: { _ in }, onDrop: {})
        session.end()
        // Post-end sends are inert; a file frame throws so the engine unwinds.
        session.sendPhotoRequest(CompoteEnvelope())
        session.sendMessageRequest(CompoteEnvelope())
        session.sendContactRequest(CompoteEnvelope())
        session.sendClipboard(text: "x", atMs: 0)
        session.requestCapability("x")
        session.dismissNotification(key: "x")
        XCTAssertThrowsError(try session.sendFileFrame(CompoteEnvelope()))
        transport.close()
    }

    func testEndIsIdempotent() {
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let session = LiveSession(channel: channel(transport), sendHeartbeat: false,
                                  onBattery: { _ in }, onDrop: {})
        session.end(); session.end()   // must not crash / double-tear
        transport.close()
    }

    /// These sends come from the main actor, and a write blocks while the link is stalled.
    func testSendsDoNotBlockTheCallerOnAStalledLink() async {
        let transport = StalledTransport()
        let session = LiveSession(channel: LiveChannel(transport: transport, connection: nil),
                                  sendHeartbeat: false, onBattery: { _ in }, onDrop: {})
        let start = Date()
        session.sendClipboard(text: "a", atMs: 1)
        session.requestCapability("files")
        session.dismissNotification(key: "k")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)

        transport.release()
        expectTrue(await waitUntil { transport.written.count == 3 })
        XCTAssertEqual(transport.written, ["clipboard", "capability", "notification"], "order is kept")
        session.end()
        transport.close()
    }

    private final class StalledTransport: FrameTransport, @unchecked Sendable {
        private let cond = NSCondition()
        private var released = false
        private var closed = false
        private var names: [String] = []
        var written: [String] { cond.lock(); defer { cond.unlock() }; return names }
        func release() { cond.lock(); released = true; cond.broadcast(); cond.unlock() }
        func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }
        func writeFrame(_ env: CompoteEnvelope) throws {
            cond.lock(); defer { cond.unlock() }
            let limit = Date().addingTimeInterval(1)
            while !released, cond.wait(until: limit) {}
            switch env.body {
            case .clipboard?: names.append("clipboard")
            case .capabilityRequest?: names.append("capability")
            case .notificationAction?: names.append("notification")
            default: names.append("other")
            }
        }
        func readFrame() throws -> CompoteEnvelope? {
            cond.lock(); defer { cond.unlock() }
            while !closed { cond.wait() }
            return nil
        }
    }
}
