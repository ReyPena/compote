package app.compote.session

import app.compote.protocol.gen.ContactsRequest
import app.compote.protocol.gen.Envelope
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * The serve pool is BOUNDED: a flooding (authenticated) peer must not be able to spawn unbounded threads.
 * A small fixed pool caps concurrent provider reads; extra requests queue (bounded memory — text frames)
 * rather than fanning out into new threads. Reads still run OFF the router/reader thread.
 */
internal const val CONTACTS_SERVE_THREADS: Int = 3

private val contactsServeThreadSeq = AtomicInteger(0)

/**
 * The Android-free core of the phone's CONTACTS feature (PROTOCOL.md §8.10): it answers the Mac's
 * browse/search + detail requests off a [ContactSource] seam, gated on the `contacts` capability + a
 * live session. It NEVER reads the socket — the [ContactsPlugin] hands inbound Contact* frames in via
 * [onInboundFrame]; every provider read + reply is offloaded to [executor] (off the reader thread + off
 * main). READ-ONLY: there is no write path and no CONTACTS write permission is ever used.
 *
 * - `ContactsRequest` -> a paged, alphabetical `ContactsList`. The limit is clamped and the opaque
 *   cursor drives stable, bounded paging; an optional `query` filters name/number/email/org. LIST rows
 *   carry all text fields but NO avatar (light pages).
 * - `ContactRequest{id}` -> the full `ContactDetail` for that id (all phones/emails/org + an optional
 *   bounded avatar), or nothing when the id is unknown.
 *
 * GATING: nothing is served unless `contacts` is enabled (toggle on AND READ_CONTACTS granted) AND a
 * session is live. Turning the capability off or dropping the session stops ALL serving immediately;
 * an already-dispatched worker re-checks the gate before it sends, so a revoke mid-flight yields nothing.
 *
 * PRIVACY: logs NOTHING — no name / number / email / org ever surfaces here; contact data rides only
 * the encrypted session and is never cached at rest.
 */
public class ContactsController(
    private val source: ContactSource,
    private val executor: Executor = Executors.newFixedThreadPool(CONTACTS_SERVE_THREADS) { r ->
        Thread(r, "contacts-serve-${contactsServeThreadSeq.incrementAndGet()}").apply { isDaemon = true }
    },
) {
    @Volatile private var enabled: Boolean = false
    @Volatile private var sink: ((Envelope) -> Unit)? = null

    /** The `contacts` capability is enabled (toggle on AND READ_CONTACTS granted). */
    public fun setCapabilityEnabled(on: Boolean) {
        enabled = on
        if (!on) source.clear()
    }

    /** Adopt the live session's send on connect, or clear it (null) on disconnect/drop/teardown. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        sink = send
        if (send == null) source.clear()
    }

    /** True iff the phone may serve now (capability enabled AND a live session). */
    public val isActive: Boolean get() = enabled && sink != null

    /** Route one inbound Contact* frame. Phone-produced cases (ContactsList/ContactDetail) are no-ops. */
    public fun onInboundFrame(env: Envelope) {
        when {
            env.hasContactsRequest() -> handleList(env.contactsRequest)
            env.hasContactRequest() -> handleDetail(env.contactRequest.id)
            else -> Unit
        }
    }

    private fun handleList(req: ContactsRequest) {
        if (!isActive) return // gated: no reply when contacts off / disconnected
        val limit = clampContactLimit(req.limit)
        val after = decodeContactCursor(req.cursor)
        val query = req.query
        executor.execute {
            val send = sink ?: return@execute
            if (!enabled) return@execute // re-check: a live toggle-off mustn't leak a page
            val rows = runCatching { source.page(ContactQuery(limit, query, after)) }.getOrElse { emptyList() }
            if (!isActive) return@execute source.clear() // ended during the scan, which just refilled it
            val items = rows.map { contactOf(it) }
            send(contactsListEnvelope(items, nextContactCursor(rows, limit)))
        }
    }

    private fun handleDetail(id: String) {
        if (!isActive || id.isEmpty()) return
        executor.execute {
            val send = sink ?: return@execute
            if (!enabled) return@execute
            val row = runCatching { source.detail(id) }.getOrNull() ?: return@execute
            send(contactDetailEnvelope(contactOf(row)))
        }
    }
}
