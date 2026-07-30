import XCTest
import Foundation
import Network
import Crypto
import CompoteProtocol
@testable import CompoteTransport

/// Cross-language interop rig, Phase F (`tools/interop/run-interop.sh`): the Swift side plays the
/// mutual-TLS **client** (the Mac) against the real JVM `:core:transport` SMS **server**
/// (`InteropSmsServerTest.kt`, the phone). Proves the SMS conversation/thread/send/incoming flow
/// (PROTOCOL.md §8, SmsConversationsRequest…SmsIncoming) interoperates over the encrypted TLS
/// session, all on ONE connection:
///
///   F1 conversations — send SmsConversationsRequest; receive SmsConversationList and assert the
///                      known fixed set arrives most-recent-first (descending date_ms) with a
///                      non-empty next_cursor and byte-exact summary fields.
///   F2 thread        — send SmsThreadRequest{thread_id}; receive SmsThread and assert the thread_id
///                      echoes, the messages carry the expected inbound/outbound mix + fields, and
///                      arrive most-recent-first.
///   F3 send          — send two SmsSendRequest{...,client_ref}; receive two SmsSendResult and
///                      correlate PURELY by client_ref (results collected into a map, not assumed in
///                      order). One result carries a real id; the other an EMPTY id — both ok=true.
///   F4 incoming      — receive an unsolicited SmsIncoming{message} and assert its fields decode.
///
/// Gated on `COMPOTE_INTEROP_DIR` (via `XCTSkip`) so it is inert under a normal `swift test`.
final class InteropSmsClientTests: XCTestCase {

    private let serverID = "jvm-sms-server"
    private let clientID = "swift-sms-client"

    func testSmsListThreadSendIncoming() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["COMPOTE_INTEROP_DIR"] else {
            throw XCTSkip("COMPOTE_INTEROP_DIR not set; interop test only runs under the harness")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)

        // Publish our cert; pin the JVM's; obtain its port (readiness signal). Mirrors Phase E.
        let identity = try DeviceIdentity.generate(deviceID: clientID)
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-sms-cert.der"), Data(identity.certificateDER))
        let jvmDER = [UInt8](try InteropIO.waitForFile(dir.appendingPathComponent("jvm-sms-cert.der"), timeout: 120))
        let portData = try InteropIO.waitForFile(dir.appendingPathComponent("jvm-sms-port.txt"), timeout: 120)
        guard let portStr = String(data: portData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let port = UInt16(portStr) else { return XCTFail("bad jvm-sms-port.txt") }
        let store = InMemoryTrustStore()
        try store.pin(deviceID: serverID, certificateDER: jvmDER)

        let conn = TlsEndpoint.connect(identity: identity, trustStore: store,
                                       expectedDeviceID: serverID, host: "127.0.0.1", port: port)
        try interopStartAndAwaitReady(conn)
        defer { conn.cancel() }
        let t = BlockingNWFrameTransport(connection: conn)

        // --- F1: SmsConversationsRequest -> SmsConversationList --------------------------------
        var convReqEnv = CompoteEnvelope()
        convReqEnv.protocolVersion = 1
        var convReq = CompoteSmsConversationsRequest()
        convReq.limit = 20
        convReqEnv.body = .smsConversationsRequest(convReq)
        try t.writeFrame(convReqEnv)

        guard let listEnv = try t.readFrame(), case .smsConversationList(let list)? = listEnv.body else {
            return XCTFail("expected SmsConversationList")
        }
        XCTAssertEqual(list.conversations.count, 2, "the fixed fake set has two conversations")
        XCTAssertFalse(list.nextCursor.isEmpty, "SmsConversationList must carry a next_cursor")
        // Most-recent-first: date_ms strictly descending.
        let convDates = list.conversations.map { $0.dateMs }
        XCTAssertEqual(convDates, convDates.sorted(by: >), "conversations must be most-recent-first (descending date_ms)")
        XCTAssertEqual(list.conversations.map { $0.threadID }, ["t-100", "t-200"], "known thread ids most-recent-first")
        // Byte-exact summary fields on the top conversation.
        let top = list.conversations[0]
        XCTAssertEqual(top.threadID, "t-100")
        XCTAssertEqual(top.address, "+15551234567")
        XCTAssertEqual(top.displayName, "Mom")
        XCTAssertEqual(top.snippet, "Dinner at 7pm")
        XCTAssertEqual(top.dateMs, 1_722_355_300_000)
        XCTAssertEqual(top.unreadCount, 2)
        let convIDs = list.conversations.map { $0.threadID }

        // --- F2: SmsThreadRequest -> SmsThread -------------------------------------------------
        var threadReqEnv = CompoteEnvelope()
        threadReqEnv.protocolVersion = 1
        var threadReq = CompoteSmsThreadRequest()
        threadReq.threadID = "t-100"
        threadReq.limit = 50
        threadReqEnv.body = .smsThreadRequest(threadReq)
        try t.writeFrame(threadReqEnv)

        guard let threadEnv = try t.readFrame(), case .smsThread(let thread)? = threadEnv.body else {
            return XCTFail("expected SmsThread")
        }
        XCTAssertEqual(thread.threadID, "t-100", "SmsThread must echo the requested thread_id")
        XCTAssertEqual(thread.messages.count, 3, "the fixed thread has three messages")
        // Most-recent-first ordering.
        let msgDates = thread.messages.map { $0.dateMs }
        XCTAssertEqual(msgDates, msgDates.sorted(by: >), "messages must be most-recent-first (descending date_ms)")
        XCTAssertEqual(thread.messages.map { $0.id }, ["m-3", "m-2", "m-1"], "known message ids most-recent-first")
        // Mix of inbound/outbound must survive the round-trip.
        XCTAssertEqual(thread.messages.map { $0.inbound }, [false, true, false], "inbound/outbound mix must round-trip")
        // Byte-exact fields on the inbound message.
        let inboundMsg = try XCTUnwrap(thread.messages.first { $0.inbound }, "one message must be inbound")
        XCTAssertEqual(inboundMsg.id, "m-2")
        XCTAssertEqual(inboundMsg.body, "Dinner at 7pm")
        XCTAssertEqual(inboundMsg.threadID, "t-100")
        XCTAssertEqual(inboundMsg.status, 0, "received messages carry status=0")
        // The outbound reply carries status=2 (sent).
        XCTAssertEqual(thread.messages[0].status, 2, "outbound message carries status=2 (sent)")
        let threadMsgIDs = thread.messages.map { $0.id }

        // --- F3: two SmsSendRequest -> two SmsSendResult, correlated by client_ref -------------
        for clientRef in ["cref-A1", "cref-A2"] {
            var sendEnv = CompoteEnvelope()
            sendEnv.protocolVersion = 1
            var send = CompoteSmsSendRequest()
            send.threadID = "t-100"
            send.address = "+15551234567"
            send.body = clientRef == "cref-A1" ? "Running late, be there soon" : "Almost home"
            send.clientRef = clientRef
            sendEnv.body = .smsSendRequest(send)
            try t.writeFrame(sendEnv)
        }
        // Read both results and index by client_ref — correlation must NOT depend on arrival order.
        var byRef: [String: CompoteSmsSendResult] = [:]
        for _ in 0..<2 {
            guard let env = try t.readFrame(), case .smsSendResult(let res)? = env.body else {
                return XCTFail("expected SmsSendResult")
            }
            byRef[res.clientRef] = res
        }
        let a1 = try XCTUnwrap(byRef["cref-A1"], "must receive an SmsSendResult echoing client_ref cref-A1")
        XCTAssertTrue(a1.ok, "cref-A1 send must report ok")
        XCTAssertFalse(a1.id.isEmpty, "cref-A1 result carries a real message id")
        let a2 = try XCTUnwrap(byRef["cref-A2"], "must receive an SmsSendResult echoing client_ref cref-A2")
        XCTAssertTrue(a2.ok, "cref-A2 send must report ok even with an empty id")
        XCTAssertTrue(a2.id.isEmpty, "cref-A2 is the empty-id case — the Mac correlates purely by client_ref")

        // --- F4: unsolicited SmsIncoming -------------------------------------------------------
        guard let incEnv = try t.readFrame(), case .smsIncoming(let incoming)? = incEnv.body else {
            return XCTFail("expected SmsIncoming push")
        }
        XCTAssertTrue(incoming.hasMessage, "SmsIncoming must carry a message")
        let inMsg = incoming.message
        XCTAssertEqual(inMsg.id, "m-incoming-1")
        XCTAssertEqual(inMsg.threadID, "t-100")
        XCTAssertEqual(inMsg.address, "+15551234567")
        XCTAssertEqual(inMsg.body, "On my way 🚗")
        XCTAssertEqual(inMsg.dateMs, 1_722_355_400_000)
        XCTAssertTrue(inMsg.inbound, "an incoming SMS is inbound")
        XCTAssertEqual(inMsg.status, 0, "an incoming SMS is status=0 received")

        let resultText = """
        conv-ids=\(convIDs.joined(separator: ","))
        conv-next-cursor=\(list.nextCursor)
        conv-order-ok=true
        thread-id=\(thread.threadID)
        thread-msg-ids=\(threadMsgIDs.joined(separator: ","))
        thread-order-ok=true
        send-A1=\(a1.clientRef)/\(a1.id)/\(a1.ok)
        send-A2-empty-id=\(a2.clientRef)/\(a2.id)/\(a2.ok)
        incoming=\(inMsg.id)/\(inMsg.body)/\(inMsg.inbound)/\(inMsg.status)

        """
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-sms-result.txt"), Data(resultText.utf8))
    }
}
