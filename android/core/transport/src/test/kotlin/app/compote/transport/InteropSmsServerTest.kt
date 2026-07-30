package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.SmsConversation
import app.compote.protocol.gen.SmsConversationList
import app.compote.protocol.gen.SmsIncoming
import app.compote.protocol.gen.SmsMessage
import app.compote.protocol.gen.SmsSendResult
import app.compote.protocol.gen.SmsThread
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import java.io.File
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Cross-language interop rig, Phase F (`tools/interop/run-interop.sh`): the JVM side plays the
 * mutual-TLS **server** in the phone role; the real Swift `CompoteTransport` client
 * (`InteropSmsClientTests.swift`) is the Mac. Proves the SMS conversation/thread/send/incoming
 * flow (PROTOCOL.md §8, SmsConversationsRequest…SmsIncoming) interoperates over the encrypted
 * TLS session, all on ONE connection:
 *
 *   F1 conversations — Swift sends SmsConversationsRequest; JVM answers SmsConversationList with a
 *                      FIXED in-memory fake set (two conversations, most-recent-first) + next_cursor.
 *   F2 thread        — Swift sends SmsThreadRequest{thread_id}; JVM answers SmsThread with fixed
 *                      messages (mix inbound/outbound), most-recent-first.
 *   F3 send          — Swift sends two SmsSendRequest{...,client_ref}; JVM echoes each client_ref in
 *                      SmsSendResult{ok=true}. One reply carries a real id; the empty-id case
 *                      (id="") proves the Mac must correlate purely by client_ref.
 *   F4 incoming      — JVM pushes an unsolicited SmsIncoming{message}; Swift decodes + asserts.
 *
 * Fixtures are entirely in-memory (NO Telephony provider, NO app-module SmsController) — the goal is
 * wire/round-trip parity. Gated on `COMPOTE_INTEROP_DIR` so it is inert under a normal
 * `./gradlew :core:transport:test`.
 */
@EnabledIfEnvironmentVariable(named = "COMPOTE_INTEROP_DIR", matches = ".+")
class InteropSmsServerTest {

    private val serverId = "jvm-sms-server"
    private val clientId = "swift-sms-client"

    private fun log(msg: String) = println("[jvm-sms] $msg")

    private fun writeAtomic(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        tmp.writeBytes(bytes)
        check(tmp.renameTo(target)) { "atomic rename failed for ${target.absolutePath}" }
    }

    private fun waitForFile(f: File, timeoutMs: Long): ByteArray {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (f.exists() && f.length() > 0) return f.readBytes()
            Thread.sleep(50)
        }
        error("timed out after ${timeoutMs}ms waiting for ${f.absolutePath}")
    }

    // Fixed fake conversation summaries — MUST stay in lock-step with the Swift client's expectations.
    private data class Conv(
        val threadId: String, val address: String, val displayName: String,
        val snippet: String, val dateMs: Long, val unreadCount: Int,
    )

    private val conversations = listOf(
        Conv("t-100", "+15551234567", "Mom", "Dinner at 7pm", 1_722_355_300_000L, 2),
        Conv("t-200", "+15559876543", "Work", "Standup moved", 1_722_355_200_000L, 0),
    )

    // Fixed fake thread for t-100 — a mix of inbound/outbound rows.
    private data class Msg(
        val id: String, val threadId: String, val address: String, val body: String,
        val dateMs: Long, val inbound: Boolean, val status: Int,
    )

    private val threadMessages = listOf(
        Msg("m-3", "t-100", "+15551234567", "See you at 7 👍", 1_722_355_300_000L, false, 2), // outbound, sent
        Msg("m-2", "t-100", "+15551234567", "Dinner at 7pm", 1_722_355_250_000L, true, 0),     // inbound, received
        Msg("m-1", "t-100", "+15551234567", "What time is dinner?", 1_722_355_200_000L, false, 2), // outbound
    )

    // client_ref -> id the phone assigns; "cref-A2" deliberately returns an EMPTY id (ok=true still).
    private val sendIds = mapOf("cref-A1" to "m-sent-9001", "cref-A2" to "")

    @Test
    fun smsListThreadSendIncoming() {
        val dir = File(System.getenv("COMPOTE_INTEROP_DIR"))
        require(dir.isDirectory) { "COMPOTE_INTEROP_DIR is not a directory: $dir" }

        // Mutual-TLS 1.3 server pinned to the Swift client cert (mirrors Phase E).
        val identity = DeviceIdentity.generate(deviceId = serverId)
        writeAtomic(File(dir, "jvm-sms-cert.der"), identity.certificate.encoded)
        val swiftDer = waitForFile(File(dir, "swift-sms-cert.der"), 120_000)
        val swiftCert = CertificateFactory.getInstance("X.509")
            .generateCertificate(swiftDer.inputStream()) as X509Certificate
        val store = InMemoryTrustStore().apply { pin(clientId, swiftCert) }

        val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = clientId))
        val ss = ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true
        ss.enabledProtocols = arrayOf("TLSv1.3")
        ss.soTimeout = 120_000
        val port = ss.localPort
        // Readiness signal LAST (listening + pinned).
        writeAtomic(File(dir, "jvm-sms-port.txt"), port.toString().toByteArray())

        var convIds = ""
        var convCursor = ""
        var threadId = ""
        var threadMsgIds = ""
        val sendResults = StringBuilder()
        var incomingId = ""

        ss.use {
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val ch = StreamFrameChannel(socket.inputStream, socket.outputStream)

                // --- F1: SmsConversationsRequest -> SmsConversationList (most-recent-first) --------
                val convReq = ch.receive() ?: error("no SmsConversationsRequest on the session")
                require(convReq.hasSmsConversationsRequest()) { "expected SmsConversationsRequest, got ${convReq.bodyCase}" }
                val sortedConvs = conversations.sortedByDescending { it.dateMs } // most-recent-first
                convCursor = "conv-cursor-${sortedConvs.last().dateMs}"
                val listing = SmsConversationList.newBuilder().setNextCursor(convCursor)
                sortedConvs.forEach { c ->
                    listing.addConversations(
                        SmsConversation.newBuilder()
                            .setThreadId(c.threadId).setAddress(c.address).setDisplayName(c.displayName)
                            .setSnippet(c.snippet).setDateMs(c.dateMs).setUnreadCount(c.unreadCount),
                    )
                }
                ch.send(Envelope.newBuilder().setProtocolVersion(1).setSmsConversationList(listing).build())
                convIds = sortedConvs.joinToString(",") { it.threadId }
                log("F1: replied SmsConversationList (${sortedConvs.size} convs, most-recent-first, next_cursor=$convCursor)")

                // --- F2: SmsThreadRequest -> SmsThread (fixed mix inbound/outbound) ----------------
                val threadReq = ch.receive() ?: error("no SmsThreadRequest on the session")
                require(threadReq.hasSmsThreadRequest()) { "expected SmsThreadRequest, got ${threadReq.bodyCase}" }
                threadId = threadReq.smsThreadRequest.threadId
                assertEquals("t-100", threadId, "F2 must open the known fixed thread")
                val sortedMsgs = threadMessages.sortedByDescending { it.dateMs } // most-recent-first
                val thread = SmsThread.newBuilder().setThreadId(threadId).setNextCursor("")
                sortedMsgs.forEach { m ->
                    thread.addMessages(
                        SmsMessage.newBuilder()
                            .setId(m.id).setThreadId(m.threadId).setAddress(m.address).setBody(m.body)
                            .setDateMs(m.dateMs).setInbound(m.inbound).setStatus(m.status),
                    )
                }
                ch.send(Envelope.newBuilder().setProtocolVersion(1).setSmsThread(thread).build())
                threadMsgIds = sortedMsgs.joinToString(",") { it.id }
                log("F2: replied SmsThread ($threadId, ${sortedMsgs.size} messages, most-recent-first)")

                // --- F3: two SmsSendRequest -> SmsSendResult (echo client_ref; one empty id) -------
                repeat(2) {
                    val sendReq = ch.receive() ?: error("no SmsSendRequest on the session")
                    require(sendReq.hasSmsSendRequest()) { "expected SmsSendRequest, got ${sendReq.bodyCase}" }
                    val req = sendReq.smsSendRequest
                    val assignedId = sendIds[req.clientRef]
                        ?: error("unexpected client_ref '${req.clientRef}' (fixtures out of lock-step)")
                    val result = SmsSendResult.newBuilder()
                        .setClientRef(req.clientRef) // echo EXACTLY what the Mac minted
                        .setId(assignedId)
                        .setOk(true)
                        .build()
                    ch.send(Envelope.newBuilder().setProtocolVersion(1).setSmsSendResult(result).build())
                    sendResults.append(if (sendResults.isEmpty()) "" else ",")
                        .append("${req.clientRef}:$assignedId:true")
                    log("F3: SmsSendResult{client_ref=${req.clientRef}, id='$assignedId', ok=true}")
                }

                // --- F4: unsolicited SmsIncoming push ----------------------------------------------
                val incoming = SmsMessage.newBuilder()
                    .setId("m-incoming-1").setThreadId("t-100").setAddress("+15551234567")
                    .setBody("On my way 🚗").setDateMs(1_722_355_400_000L).setInbound(true).setStatus(0)
                    .build()
                ch.send(
                    Envelope.newBuilder().setProtocolVersion(1)
                        .setSmsIncoming(SmsIncoming.newBuilder().setMessage(incoming)).build(),
                )
                incomingId = incoming.id
                log("F4: pushed SmsIncoming{message.id=$incomingId}")
            }
        }

        writeAtomic(
            File(dir, "jvm-sms-result.txt"),
            ("conv-ids=$convIds\n" +
                "conv-next-cursor=$convCursor\n" +
                "thread-id=$threadId\n" +
                "thread-msg-ids=$threadMsgIds\n" +
                "send-results=$sendResults\n" +
                "incoming-id=$incomingId\n").toByteArray(),
        )
    }
}
