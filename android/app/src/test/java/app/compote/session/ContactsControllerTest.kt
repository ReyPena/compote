package app.compote.session

import app.compote.protocol.gen.ContactRequest
import app.compote.protocol.gen.ContactsRequest
import app.compote.protocol.gen.Envelope
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Drives [ContactsController] against a fake [ContactSource] (an in-memory ContactsContract stand-in):
 * a ContactsRequest pages alphabetically with an advancing cursor; a `query` filters name/number/email;
 * a ContactRequest returns the FULL detail (all fields + a bounded avatar); and everything is gated on
 * contacts + a live session (off / denied / disconnected serve nothing).
 */
class ContactsControllerTest {

    private val sink = LinkedBlockingQueue<Envelope>()

    @After fun tearDown() = sink.clear()

    /**
     * In-memory contact book honoring the alphabetical (name, id) paging + `query` search contract using
     * the SAME pure model functions the production source relies on (so the controller's threading of
     * cursor + query is exercised end-to-end). Detail attaches a bounded avatar.
     */
    private class FakeBook(
        private val all: List<ContactRow>,
        private val avatars: Map<String, ByteArray> = emptyMap(),
    ) : ContactSource {
        override fun page(query: ContactQuery): List<ContactRow> =
            all.asSequence()
                .filter { contactMatchesQuery(it, query.query) }
                .sortedWith(contactAlphabetical)
                .filter { r -> query.after?.let { contactIsAfter(r, it) } ?: true }
                .take(query.limit)
                .map { it.copy(avatarJpeg = null) } // LIST carries no avatar
                .toList()

        override fun detail(id: String): ContactRow? =
            all.firstOrNull { it.id == id }?.copy(avatarJpeg = avatars[id])
    }

    private fun controller(source: ContactSource): ContactsController =
        ContactsController(source = source).apply {
            setCapabilityEnabled(true)
            setSession { env -> sink.put(env) }
        }

    private fun awaitFrame(ms: Long = 5_000, pred: (Envelope) -> Boolean): Envelope {
        val deadline = System.currentTimeMillis() + ms
        while (System.currentTimeMillis() < deadline) {
            val e = sink.poll(50, TimeUnit.MILLISECONDS) ?: continue
            if (pred(e)) return e
        }
        throw AssertionError("expected frame never arrived")
    }

    private fun listReq(limit: Int, cursor: String = "", query: String = ""): Envelope =
        Envelope.newBuilder().setContactsRequest(
            ContactsRequest.newBuilder().setLimit(limit).setCursor(cursor).setQuery(query),
        ).build()

    private fun person(id: String, name: String, phone: String = "", email: String = "", org: String = "") =
        ContactRow(
            id = id,
            displayName = name,
            phones = if (phone.isEmpty()) emptyList() else listOf(ContactFieldData("mobile", phone)),
            emails = if (email.isEmpty()) emptyList() else listOf(ContactFieldData("work", email)),
            org = org,
        )

    // ---- 1. list: alphabetical, paged, cursor advances ------------------------------------------

    @Test
    fun listPagesAlphabeticallyWithAdvancingCursor() {
        val book = FakeBook(
            listOf(
                person("5", "Eve"), person("1", "Alice"), person("3", "Carol"),
                person("2", "Bob"), person("4", "Dave"),
            ),
        )
        val c = controller(book)

        c.onInboundFrame(listReq(limit = 2))
        val page1 = awaitFrame { it.hasContactsList() }.contactsList
        assertEquals(listOf("Alice", "Bob"), page1.contactsList.map { it.displayName })
        assertTrue(page1.nextCursor.isNotEmpty())

        c.onInboundFrame(listReq(limit = 2, cursor = page1.nextCursor))
        val page2 = awaitFrame { it.hasContactsList() }.contactsList
        assertEquals(listOf("Carol", "Dave"), page2.contactsList.map { it.displayName })
        assertTrue(page2.nextCursor.isNotEmpty())

        c.onInboundFrame(listReq(limit = 2, cursor = page2.nextCursor))
        val page3 = awaitFrame { it.hasContactsList() }.contactsList
        assertEquals(listOf("Eve"), page3.contactsList.map { it.displayName }) // last, under-filled
        assertEquals("no more pages => empty cursor", "", page3.nextCursor)
    }

    @Test
    fun listRowsCarryNoAvatar() {
        val book = FakeBook(listOf(person("1", "Alice")), avatars = mapOf("1" to ByteArray(100) { 1 }))
        val c = controller(book)
        c.onInboundFrame(listReq(limit = 10))
        val page = awaitFrame { it.hasContactsList() }.contactsList
        assertTrue("LIST rows never carry an avatar", page.contactsList.single().avatarThumb.isEmpty)
    }

    // ---- 2. search: query filters name / number / email -----------------------------------------

    @Test
    fun queryFiltersByNameNumberAndEmail() {
        val book = FakeBook(
            listOf(
                person("1", "Alice Anderson", phone = "555-111-2222", email = "alice@corp.example"),
                person("2", "Bob Baker", phone = "555-333-4444", email = "bob@shop.example"),
                person("3", "Carol Clark", phone = "555-333-9999", email = "carol@corp.example"),
            ),
        )
        val c = controller(book)

        c.onInboundFrame(listReq(limit = 10, query = "baker"))
        assertEquals(listOf("Bob Baker"), awaitFrame { it.hasContactsList() }.contactsList.contactsList.map { it.displayName })

        c.onInboundFrame(listReq(limit = 10, query = "corp.example"))
        assertEquals(
            listOf("Alice Anderson", "Carol Clark"),
            awaitFrame { it.hasContactsList() }.contactsList.contactsList.map { it.displayName },
        )

        c.onInboundFrame(listReq(limit = 10, query = "5553334444"))
        assertEquals(listOf("Bob Baker"), awaitFrame { it.hasContactsList() }.contactsList.contactsList.map { it.displayName })
    }

    // ---- 3. detail: full contact + bounded avatar -----------------------------------------------

    @Test
    fun contactRequestReturnsFullDetailWithAvatar() {
        val full = ContactRow(
            id = "7",
            displayName = "Bob Baker",
            phones = listOf(ContactFieldData("home", "555-0001"), ContactFieldData("work", "555-0002")),
            emails = listOf(ContactFieldData("work", "bob@x.example")),
            org = "Bakery",
        )
        val book = FakeBook(listOf(full), avatars = mapOf("7" to ByteArray(4_000) { 9 }))
        val c = controller(book)

        c.onInboundFrame(Envelope.newBuilder().setContactRequest(ContactRequest.newBuilder().setId("7")).build())
        val detail = awaitFrame { it.hasContactDetail() }.contactDetail.contact
        assertEquals("Bob Baker", detail.displayName)
        assertEquals(2, detail.phonesList.size)
        assertEquals(1, detail.emailsList.size)
        assertEquals("Bakery", detail.org)
        assertEquals("avatar within budget is carried on detail", 4_000, detail.avatarThumb.size())
    }

    @Test
    fun contactRequestForUnknownOrEmptyIdSendsNothing() {
        val c = controller(FakeBook(listOf(person("1", "Alice"))))
        c.onInboundFrame(Envelope.newBuilder().setContactRequest(ContactRequest.newBuilder().setId("nope")).build())
        c.onInboundFrame(Envelope.newBuilder().setContactRequest(ContactRequest.newBuilder().setId("")).build())
        Thread.sleep(200)
        assertNull("no frame for an unknown / empty id", sink.poll())
    }

    // ---- 4. gating: off / denied / disconnected serve nothing -----------------------------------

    @Test
    fun servesNothingWhenCapabilityOff() {
        val c = ContactsController(FakeBook(listOf(person("1", "Alice")))).apply { setSession { sink.put(it) } }
        c.setCapabilityEnabled(false) // toggle off / permission denied
        c.onInboundFrame(listReq(limit = 5))
        c.onInboundFrame(Envelope.newBuilder().setContactRequest(ContactRequest.newBuilder().setId("1")).build())
        Thread.sleep(200)
        assertNull("nothing may be served while contacts is off/denied", sink.poll())
        assertFalse(c.isActive)
    }

    // ---- 5. serve pool is bounded (a flooding peer can't spawn unbounded threads) ----------------

    @Test
    fun rapidRequestsAreServedOnABoundedThreadPool() {
        val threadNames = java.util.Collections.synchronizedSet(HashSet<String>())
        val book = object : ContactSource {
            override fun page(query: ContactQuery): List<ContactRow> {
                threadNames.add(Thread.currentThread().name)
                Thread.sleep(5) // hold the worker briefly so a flood would pile up threads if unbounded
                return listOf(person("1", "Alice"))
            }
            override fun detail(id: String): ContactRow? = null
        }
        val c = controller(book)
        val flood = 200
        repeat(flood) { c.onInboundFrame(listReq(limit = 5)) }
        repeat(flood) { awaitFrame { it.hasContactsList() } }
        assertTrue(
            "the serve pool must stay bounded (<= CONTACTS_SERVE_THREADS distinct threads), saw ${threadNames.size}",
            threadNames.size <= CONTACTS_SERVE_THREADS,
        )
    }

    @Test
    fun servesNothingWhenDisconnected() {
        val c = ContactsController(FakeBook(listOf(person("1", "Alice")))).apply { setCapabilityEnabled(true) }
        c.setSession(null) // no live session
        c.onInboundFrame(listReq(limit = 5))
        Thread.sleep(200)
        assertNull("nothing may be served while disconnected", sink.poll())
        assertFalse(c.isActive)
    }
}
