package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.SmsSendRequest
import java.util.ArrayDeque
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/** Max SMS sends the phone will accept per [SMS_SEND_RATE_WINDOW_MS] window; excess is rejected honestly. */
public const val SMS_SEND_RATE_LIMIT: Int = 10

/** The sliding-window length for the send rate cap (ms). */
public const val SMS_SEND_RATE_WINDOW_MS: Long = 60_000L

/** Max send worker threads: each send blocks up to ~30s on the sent-PendingIntent latch, so this is
 *  a small BOUNDED pool (excess sends queue) — a flood can never spawn a thread per request. */
public const val SMS_MAX_CONCURRENT_SENDS: Int = 2

/**
 * The Android-free core of the phone's MESSAGES / SMS feature (PROTOCOL.md §8.9): it answers the Mac's
 * conversation/thread/send requests off an [SmsStore] + [SmsSender] seam, resolves contact names via a
 * contacts-optional [SmsNameResolver], and pushes a live [SmsIncoming] on a newly-received SMS — all
 * gated on the `messages` capability + a live session. It NEVER reads the socket: the [SmsPlugin] hands
 * inbound Sms* frames in via [onInboundFrame], and the [SmsBridge]'s broadcast receiver hands a new
 * message in via [onIncoming]. Every store read / send / reply is offloaded to [executor] (off the
 * reader/broadcast thread + off main).
 *
 * - `SmsConversationsRequest` -> a paged, most-recent-first `SmsConversationList`. The limit is clamped
 *   and the opaque cursor drives stable, bounded paging; each row's `display_name` is resolved via the
 *   contacts-optional resolver (empty when `contacts` is not granted — address-only, no hard dependency).
 * - `SmsThreadRequest` -> a paged, most-recent-first `SmsThread` for one thread id.
 * - `SmsSendRequest` -> `SmsSender.send` (multipart for long bodies), an honest `SmsSendResult`
 *   (client_ref echoed; ok=false + error on failure), and a best-effort mirror of the sent row.
 *
 * ABUSE/RESOURCE BOUND: [SmsSender.send] blocks a worker up to ~30s on the platform sent-callback, so
 * sends run on a small BOUNDED [sendExecutor] (excess QUEUE — a flood can't spawn a thread per request)
 * and a sliding-window rate cap ([maxSendsPerWindow] per [sendWindowMs]) rejects excess sends with an
 * honest `SmsSendResult{ok=false, error="rate-limited"}` (client_ref preserved) — checked on the caller
 * thread so an over-cap flood never even enqueues work. Reads/pushes use the separate [executor].
 *
 * GATING: nothing is served or pushed unless `messages` is enabled (toggle on AND SMS permissions
 * granted) AND a session is live. Turning the capability off or dropping the session stops ALL flow
 * immediately (the [SmsBridge] also unregisters the receiver so no new SMS is even observed).
 *
 * PRIVACY: logs NOTHING — no body / address / snippet ever surfaces here; message data rides only the
 * encrypted session and is never cached at rest.
 */
public class SmsController(
    private val store: SmsStore,
    private val sender: SmsSender,
    private val nameResolver: SmsNameResolver = SmsNameResolver { "" },
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    private val executor: Executor = Executors.newCachedThreadPool { r ->
        Thread(r, "sms-serve").apply { isDaemon = true }
    },
    private val sendExecutor: Executor = Executors.newFixedThreadPool(SMS_MAX_CONCURRENT_SENDS) { r ->
        Thread(r, "sms-send").apply { isDaemon = true }
    },
    private val maxSendsPerWindow: Int = SMS_SEND_RATE_LIMIT,
    private val sendWindowMs: Long = SMS_SEND_RATE_WINDOW_MS,
) {
    @Volatile private var enabled: Boolean = false
    @Volatile private var sink: ((Envelope) -> Unit)? = null

    // Sliding window of accepted-send timestamps (ms), guarded by [rateLock]. Bounded by [maxSendsPerWindow].
    private val rateLock = Any()
    private val sendTimes = ArrayDeque<Long>()

    /** The `messages` capability is enabled (toggle on AND SMS permissions granted). */
    public fun setCapabilityEnabled(on: Boolean) {
        enabled = on
    }

    /** Adopt the live session's send on connect, or clear it (null) on disconnect/drop/teardown. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        sink = send
    }

    /** True iff the phone may serve/push now (capability enabled AND a live session). */
    public val isActive: Boolean get() = enabled && sink != null

    /** Route one inbound Sms* frame. Phone-produced cases (List/Thread/Result/Incoming) are no-ops. */
    public fun onInboundFrame(env: Envelope) {
        when {
            env.hasSmsConversationsRequest() -> handleConversations(env)
            env.hasSmsThreadRequest() -> handleThread(env)
            env.hasSmsSendRequest() -> handleSend(env.smsSendRequest)
            else -> Unit
        }
    }

    /** A newly-received SMS from the broadcast receiver → push [SmsIncoming] when active (else drop). */
    public fun onIncoming(row: SmsMessageRow) {
        if (!isActive) return
        executor.execute {
            val send = sink ?: return@execute
            if (!enabled) return@execute
            send(smsIncomingEnvelope(row))
        }
    }

    private fun handleConversations(env: Envelope) {
        if (!isActive) return // gated: no reply when messages off / disconnected
        val req = env.smsConversationsRequest
        val limit = clampSmsLimit(req.limit)
        val after = decodeSmsCursor(req.cursor)
        executor.execute {
            val send = sink ?: return@execute
            if (!enabled) return@execute
            val rows = runCatching { store.conversations(SmsPageQuery(limit, after)) }.getOrElse { emptyList() }
            val items = rows.map { smsConversationOf(it, resolveName(it.address)) }
            val last = rows.lastOrNull()
            send(smsConversationListEnvelope(items, nextSmsCursor(last?.dateMs, last?.threadId, rows.size, limit)))
        }
    }

    private fun handleThread(env: Envelope) {
        if (!isActive) return
        val req = env.smsThreadRequest
        val threadId = req.threadId
        if (threadId.isEmpty()) return
        val limit = clampSmsLimit(req.limit)
        val after = decodeSmsCursor(req.cursor)
        executor.execute {
            val send = sink ?: return@execute
            if (!enabled) return@execute
            val rows = runCatching { store.thread(threadId, SmsPageQuery(limit, after)) }.getOrElse { emptyList() }
            val items = rows.map { smsMessageOf(it) }
            val last = rows.lastOrNull()
            send(smsThreadEnvelope(threadId, items, nextSmsCursor(last?.dateMs, last?.id, rows.size, limit)))
        }
    }

    private fun handleSend(req: SmsSendRequest) {
        if (!isActive) return
        val address = req.address
        val body = req.body
        val threadId = req.threadId
        val clientRef = req.clientRef
        // Validate + rate-check on the caller (router) thread so bad/over-cap requests never enqueue a
        // (possibly-blocking) send task. Neither check blocks. Invalid requests don't spend rate budget.
        if (address.isEmpty() || body.isEmpty()) {
            replySendResult(clientRef, "", ok = false, error = "invalid-request")
            return
        }
        if (!acceptSend(nowMs())) {
            replySendResult(clientRef, "", ok = false, error = "rate-limited")
            return
        }
        sendExecutor.execute {
            val send = sink ?: return@execute
            if (!enabled) return@execute
            val outcome = runCatching { sender.send(address, body) }
                .getOrElse { SmsSendOutcome(ok = false, error = "send-failed") }
            if (!outcome.ok) {
                send(smsSendResultEnvelope(clientRef, "", ok = false, error = outcome.error.ifEmpty { "send-failed" }))
                return@execute
            }
            // Mirror the sent row into the provider (best-effort; a non-default SMS app can't write it —
            // then the id is empty and the Mac keeps its optimistic bubble). Never throws.
            val mirroredId = runCatching { store.mirrorSent(threadId, address, body, nowMs()) }.getOrNull()
            val id = outcome.id.ifEmpty { mirroredId ?: "" }
            send(smsSendResultEnvelope(clientRef, id, ok = true, error = ""))
        }
    }

    /** Sliding-window rate cap: true (and records [now]) if under [maxSendsPerWindow] in the last
     *  [sendWindowMs]; false when the cap is reached, so the caller replies with an honest rejection. */
    private fun acceptSend(now: Long): Boolean = synchronized(rateLock) {
        val cutoff = now - sendWindowMs
        while (true) {
            val head = sendTimes.peekFirst() ?: break
            if (head <= cutoff) sendTimes.pollFirst() else break
        }
        if (sendTimes.size >= maxSendsPerWindow) {
            false
        } else {
            sendTimes.addLast(now)
            true
        }
    }

    /** Emit an [SmsSendResult] on the quick serve [executor] (never the bounded send pool, so a reject
     *  can't queue behind blocking sends). Honors the live gate. */
    private fun replySendResult(clientRef: String, id: String, ok: Boolean, error: String) {
        executor.execute {
            val send = sink ?: return@execute
            if (!enabled) return@execute
            send(smsSendResultEnvelope(clientRef, id, ok = ok, error = error))
        }
    }

    private fun resolveName(address: String): String =
        if (address.isEmpty()) "" else runCatching { nameResolver.displayName(address) }.getOrDefault("")
}
