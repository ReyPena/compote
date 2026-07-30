package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.SmsConversationsRequest
import app.compote.protocol.gen.SmsSendRequest
import app.compote.protocol.gen.SmsThreadRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Drives [SmsController] against a fake [SmsStore] / [SmsSender] (in-memory `content://sms` stand-ins):
 * conversations page most-recent-first with an advancing cursor; a thread pages within itself; a send
 * calls the sender + replies `SmsSendResult(ok)` (or ok=false on failure); a broadcast pushes
 * `SmsIncoming`; and NOTHING flows when the capability is off / disconnected. NO body/address is logged.
 */
class SmsControllerTest {

    private val sink = LinkedBlockingQueue<Envelope>()

    @After fun tearDown() = sink.clear()

    // ---- fakes ---------------------------------------------------------------------------------

    /** In-memory store implementing the most-recent-first (dateMs desc, id desc) paging contract. */
    private class FakeStore(
        val convos: List<SmsConversationRow> = emptyList(),
        val threads: Map<String, List<SmsMessageRow>> = emptyMap(),
        val mirrorId: String? = "mirror-1",
    ) : SmsStore {
        val sentMirrors = CopyOnWriteArrayList<Triple<String, String, String>>()

        override fun conversations(query: SmsPageQuery): List<SmsConversationRow> =
            convos.sortedWith(compareByDescending<SmsConversationRow> { it.dateMs }.thenByDescending { it.threadId })
                .filter { c ->
                    val a = query.after ?: return@filter true
                    c.dateMs < a.dateMs || (c.dateMs == a.dateMs && c.threadId < a.id)
                }
                .take(query.limit)

        override fun thread(threadId: String, query: SmsPageQuery): List<SmsMessageRow> =
            (threads[threadId] ?: emptyList())
                .sortedWith(compareByDescending<SmsMessageRow> { it.dateMs }.thenByDescending { it.id })
                .filter { m ->
                    val a = query.after ?: return@filter true
                    m.dateMs < a.dateMs || (m.dateMs == a.dateMs && m.id < a.id)
                }
                .take(query.limit)

        override fun mirrorSent(threadId: String, address: String, body: String, dateMs: Long): String? {
            sentMirrors.add(Triple(threadId, address, body))
            return mirrorId
        }
    }

    private fun controller(
        store: SmsStore,
        sender: SmsSender = SmsSender { _, _ -> SmsSendOutcome(ok = true) },
        nameResolver: SmsNameResolver = SmsNameResolver { "" },
        enabled: Boolean = true,
        session: Boolean = true,
    ): SmsController = SmsController(store = store, sender = sender, nameResolver = nameResolver, nowMs = { 1000L }).apply {
        setCapabilityEnabled(enabled)
        if (session) setSession { env -> sink.put(env) }
    }

    private fun awaitFrame(ms: Long = 5_000, pred: (Envelope) -> Boolean): Envelope {
        val deadline = System.currentTimeMillis() + ms
        while (System.currentTimeMillis() < deadline) {
            val e = sink.poll(50, TimeUnit.MILLISECONDS) ?: continue
            if (pred(e)) return e
        }
        throw AssertionError("expected frame never arrived")
    }

    private fun noFrame(ms: Long = 300) {
        val e = sink.poll(ms, TimeUnit.MILLISECONDS)
        assertEquals("expected no frame while gated", null, e)
    }

    private fun convo(id: String, dateMs: Long, address: String = "+1$id", unread: Int = 0) =
        SmsConversationRow(id, address, "snippet-$id", dateMs, unread)

    private fun msg(id: String, threadId: String, dateMs: Long, inbound: Boolean = true) =
        SmsMessageRow(id, threadId, "+1555", "body-$id", dateMs, inbound, if (inbound) 0 else 2)

    private fun convosReq(limit: Int, cursor: String = ""): Envelope =
        Envelope.newBuilder().setSmsConversationsRequest(
            SmsConversationsRequest.newBuilder().setLimit(limit).setCursor(cursor),
        ).build()

    private fun threadReq(threadId: String, limit: Int, cursor: String = ""): Envelope =
        Envelope.newBuilder().setSmsThreadRequest(
            SmsThreadRequest.newBuilder().setThreadId(threadId).setLimit(limit).setCursor(cursor),
        ).build()

    private fun sendReq(address: String, body: String, ref: String = "ref-1", threadId: String = ""): Envelope =
        Envelope.newBuilder().setSmsSendRequest(
            SmsSendRequest.newBuilder().setAddress(address).setBody(body).setClientRef(ref).setThreadId(threadId),
        ).build()

    // ---- conversations -------------------------------------------------------------------------

    @Test fun conversationsPageMostRecentFirstThenCursorAdvances() {
        val store = FakeStore(
            convos = listOf(convo("a", 100), convo("b", 300), convo("c", 200), convo("d", 400)),
        )
        val c = controller(store)

        c.onInboundFrame(convosReq(limit = 2))
        val page1 = awaitFrame { it.hasSmsConversationList() }.smsConversationList
        // most-recent-first: d(400), b(300)
        assertEquals(listOf("d", "b"), page1.conversationsList.map { it.threadId })
        assertTrue("full page => a next_cursor", page1.nextCursor.isNotEmpty())

        c.onInboundFrame(convosReq(limit = 2, cursor = page1.nextCursor))
        val page2 = awaitFrame { it.hasSmsConversationList() }.smsConversationList
        assertEquals(listOf("c", "a"), page2.conversationsList.map { it.threadId })
        // under-filled? exactly 2 remain so page fills; ask once more to prove the end.
        c.onInboundFrame(convosReq(limit = 2, cursor = page2.nextCursor))
        val page3 = awaitFrame { it.hasSmsConversationList() }.smsConversationList
        assertTrue(page3.conversationsList.isEmpty())
        assertTrue("end of data => empty next_cursor", page3.nextCursor.isEmpty())
    }

    @Test fun conversationsResolveContactNameWhenAvailableElseAddressOnly() {
        val store = FakeStore(convos = listOf(convo("a", 100, address = "+15551234")))
        val withName = controller(store, nameResolver = { addr -> if (addr == "+15551234") "Alice" else "" })
        withName.onInboundFrame(convosReq(limit = 10))
        val named = awaitFrame { it.hasSmsConversationList() }.smsConversationList.conversationsList.single()
        assertEquals("Alice", named.displayName)
        assertEquals("+15551234", named.address)

        sink.clear()
        // No contacts permission → resolver returns "" → address-only, no hard dependency / crash.
        val noName = controller(FakeStore(convos = listOf(convo("a", 100, address = "+15551234"))))
        noName.onInboundFrame(convosReq(limit = 10))
        val plain = awaitFrame { it.hasSmsConversationList() }.smsConversationList.conversationsList.single()
        assertEquals("", plain.displayName)
        assertEquals("+15551234", plain.address)
    }

    // ---- thread --------------------------------------------------------------------------------

    @Test fun threadPagesMostRecentFirstWithinTheThread() {
        val store = FakeStore(
            threads = mapOf(
                "t1" to listOf(msg("m1", "t1", 10), msg("m2", "t1", 30), msg("m3", "t1", 20)),
                "t2" to listOf(msg("x1", "t2", 999)),
            ),
        )
        val c = controller(store)
        c.onInboundFrame(threadReq("t1", limit = 2))
        val page1 = awaitFrame { it.hasSmsThread() }.smsThread
        assertEquals("t1", page1.threadId)
        assertEquals(listOf("m2", "m3"), page1.messagesList.map { it.id }) // 30, 20
        assertTrue(page1.nextCursor.isNotEmpty())

        c.onInboundFrame(threadReq("t1", limit = 2, cursor = page1.nextCursor))
        val page2 = awaitFrame { it.hasSmsThread() }.smsThread
        assertEquals(listOf("m1"), page2.messagesList.map { it.id }) // 10
        assertTrue("under-filled => end", page2.nextCursor.isEmpty())
    }

    @Test fun emptyThreadIdIsIgnored() {
        val c = controller(FakeStore())
        c.onInboundFrame(threadReq("", limit = 5))
        noFrame()
    }

    // ---- send ----------------------------------------------------------------------------------

    @Test fun sendInvokesSenderAndRepliesOkAndMirrorsRow() {
        val store = FakeStore()
        val sent = CopyOnWriteArrayList<Pair<String, String>>()
        val c = controller(store, sender = { addr, body -> sent.add(addr to body); SmsSendOutcome(ok = true) })
        c.onInboundFrame(sendReq("+15550001", "hello", ref = "r9", threadId = "t7"))
        val res = awaitFrame { it.hasSmsSendResult() }.smsSendResult
        assertTrue(res.ok)
        assertEquals("r9", res.clientRef)
        assertEquals("mirror-1", res.id)
        assertEquals(1, sent.size)
        assertEquals("+15550001" to "hello", sent.single())
        assertEquals(1, store.sentMirrors.size) // mirrored the sent row
    }

    @Test fun sendFailureRepliesOkFalseWithErrorAndNoMirror() {
        val store = FakeStore()
        val c = controller(store, sender = { _, _ -> SmsSendOutcome(ok = false, error = "no-service") })
        c.onInboundFrame(sendReq("+15550002", "hi", ref = "r1"))
        val res = awaitFrame { it.hasSmsSendResult() }.smsSendResult
        assertFalse(res.ok)
        assertEquals("r1", res.clientRef)
        assertEquals("no-service", res.error)
        assertTrue(res.id.isEmpty())
        assertTrue("no mirror on failure", store.sentMirrors.isEmpty())
    }

    @Test fun senderThrowingIsHandledHonestlyAsFailure() {
        val c = controller(FakeStore(), sender = { _, _ -> throw RuntimeException("boom") })
        c.onInboundFrame(sendReq("+1555", "x", ref = "r2"))
        val res = awaitFrame { it.hasSmsSendResult() }.smsSendResult
        assertFalse(res.ok)
        assertEquals("r2", res.clientRef)
        assertTrue(res.error.isNotEmpty())
    }

    @Test fun sendWithEmptyAddressOrBodyIsRejected() {
        val c = controller(FakeStore(), sender = { _, _ -> SmsSendOutcome(ok = true) })
        c.onInboundFrame(sendReq("", "body", ref = "r3"))
        val res = awaitFrame { it.hasSmsSendResult() }.smsSendResult
        assertFalse(res.ok)
        assertEquals("r3", res.clientRef)
    }

    // ---- live incoming -------------------------------------------------------------------------

    @Test fun incomingSmsPushesSmsIncomingWhenActive() {
        val c = controller(FakeStore())
        c.onIncoming(msg("in1", "t1", 500, inbound = true))
        val incoming = awaitFrame { it.hasSmsIncoming() }.smsIncoming.message
        assertEquals("in1", incoming.id)
        assertTrue(incoming.inbound)
        assertEquals(SMS_STATUS_RECEIVED, incoming.status)
    }

    // ---- gating --------------------------------------------------------------------------------

    @Test fun noFlowWhenCapabilityDisabled() {
        val c = controller(FakeStore(convos = listOf(convo("a", 1))), enabled = false)
        c.onInboundFrame(convosReq(limit = 5))
        c.onIncoming(msg("in", "t", 1))
        c.onInboundFrame(sendReq("+1555", "x"))
        assertFalse(c.isActive)
        noFrame()
    }

    @Test fun noFlowWhenDisconnected() {
        val c = controller(FakeStore(convos = listOf(convo("a", 1))), session = false)
        c.onInboundFrame(convosReq(limit = 5))
        c.onIncoming(msg("in", "t", 1))
        assertFalse(c.isActive)
        noFrame()
    }

    @Test fun disablingMidSessionStopsIncoming() {
        val c = controller(FakeStore())
        c.setCapabilityEnabled(false)
        c.onIncoming(msg("in", "t", 1))
        noFrame()
    }

    // ---- send is bounded (abuse / resource) ----------------------------------------------------

    @Test fun excessRapidSendsAreRejectedHonestlyByTheRateCap() {
        // A chatty/malicious Mac firing many SmsSendRequests must not all go through: beyond the
        // per-window cap the phone replies ok=false with an honest error (client_ref preserved), NEVER
        // silently dropping and never invoking the sender for the excess.
        val cap = 3
        val attempted = CopyOnWriteArrayList<String>()
        val c = SmsController(
            store = FakeStore(),
            sender = { addr, _ -> attempted.add(addr); SmsSendOutcome(ok = true) },
            nowMs = { 1000L }, // frozen clock → sliding window never advances within the test
            maxSendsPerWindow = cap,
        ).apply {
            setCapabilityEnabled(true)
            setSession { env -> sink.put(env) }
        }

        val total = 5
        repeat(total) { i -> c.onInboundFrame(sendReq("+1555000$i", "hi", ref = "r$i")) }

        val results = ArrayList<Boolean>(total)
        var rejectedRef: String? = null
        repeat(total) {
            val res = awaitFrame { it.hasSmsSendResult() }.smsSendResult
            results.add(res.ok)
            if (!res.ok) {
                assertTrue("reject carries an honest error", res.error.isNotEmpty())
                rejectedRef = res.clientRef
            }
        }
        assertEquals("exactly cap sends succeed", cap, results.count { it })
        assertEquals("the rest are rejected honestly", total - cap, results.count { !it })
        assertEquals("sender is invoked ONLY for the accepted sends", cap, attempted.size)
        assertTrue("a rejected result echoes its client_ref", rejectedRef!!.isNotEmpty())
    }

    @Test fun manyRapidSendsDoNotSpawnUnboundedThreads() {
        // Each send blocks a worker up to 30s on the sent-PendingIntent latch; a bounded send executor
        // must cap concurrent send threads (excess queue) so a flood can't spawn a thread per request.
        val maxConcurrent = 2
        val inFlight = AtomicInteger(0)
        val peak = AtomicInteger(0)
        val gate = CountDownLatch(1)
        val running = CountDownLatch(maxConcurrent)
        val c = SmsController(
            store = FakeStore(),
            sender = { _, _ ->
                val n = inFlight.incrementAndGet()
                peak.updateAndGet { if (n > it) n else it }
                running.countDown()
                gate.await() // hold the worker like a real blocking send
                inFlight.decrementAndGet()
                SmsSendOutcome(ok = true)
            },
            nowMs = { 1000L },
            maxSendsPerWindow = 100, // don't let the rate cap mask the concurrency bound
            sendExecutor = Executors.newFixedThreadPool(maxConcurrent) { r ->
                java.lang.Thread(r, "sms-send-test").apply { isDaemon = true }
            },
        ).apply {
            setCapabilityEnabled(true)
            setSession { env -> sink.put(env) }
        }

        repeat(8) { i -> c.onInboundFrame(sendReq("+1555111$i", "hi", ref = "s$i")) }
        assertTrue("bounded pool runs up to the cap", running.await(5, TimeUnit.SECONDS))
        Thread.sleep(150) // give any (wrongly) unbounded worker a chance to start
        assertTrue("concurrent send threads never exceed the bound", peak.get() <= maxConcurrent)

        gate.countDown()
        repeat(8) { awaitFrame { it.hasSmsSendResult() } } // all eventually complete (queued, not dropped)
    }
}
