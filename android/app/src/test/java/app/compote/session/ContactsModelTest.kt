package app.compote.session

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure-logic tests for the CONTACTS model (PROTOCOL.md §8.10): limit clamping, opaque cursor round-trip,
 * next-cursor termination, the search predicate (name/number/email/org + digits-only phone), and the
 * row→proto mapping incl. the avatar budget (over-budget/absent → omitted).
 */
class ContactsModelTest {

    private fun row(
        id: String,
        name: String,
        phones: List<ContactFieldData> = emptyList(),
        emails: List<ContactFieldData> = emptyList(),
        org: String = "",
        avatar: ByteArray? = null,
    ) = ContactRow(id, name, phones, emails, org, avatar)

    // ---- limit clamp ----------------------------------------------------------------------------

    @Test
    fun clampDefaultsAndBounds() {
        assertEquals(CONTACT_PAGE_DEFAULT, clampContactLimit(0))
        assertEquals(CONTACT_PAGE_DEFAULT, clampContactLimit(-5))
        assertEquals(50, clampContactLimit(50))
        assertEquals(CONTACT_PAGE_MAX, clampContactLimit(CONTACT_PAGE_MAX + 1000))
    }

    // ---- cursor round-trip ----------------------------------------------------------------------

    @Test
    fun cursorRoundTripsIncludingAwkwardDisplayName() {
        val cursor = ContactCursor(displayName = "Zoë O'Neil\nMcTest", id = "42")
        val decoded = decodeContactCursor(encodeContactCursor(cursor))
        assertEquals(cursor, decoded)
    }

    @Test
    fun emptyOrMalformedCursorDecodesToNull() {
        assertNull(decodeContactCursor(""))
        assertNull(decodeContactCursor("!!!not-base64!!!"))
    }

    @Test
    fun nextCursorEmptyWhenPageUnderfilled() {
        val rows = listOf(row("1", "Ann"), row("2", "Bob"))
        assertEquals("", nextContactCursor(rows, limit = 5)) // under-filled => end
        assertEquals("", nextContactCursor(emptyList(), limit = 5))
        val full = nextContactCursor(rows, limit = 2) // full page => carries a cursor
        assertTrue(full.isNotEmpty())
        assertEquals(ContactCursor("Bob", "2"), decodeContactCursor(full))
    }

    // ---- alphabetical ordering + after predicate ------------------------------------------------

    @Test
    fun alphabeticalIsCaseInsensitiveWithNumericIdTiebreak() {
        val sorted = listOf(row("10", "bob"), row("2", "Bob"), row("3", "alice"))
            .sortedWith(contactAlphabetical)
        // "alice" first; then the two "bob" ties broken by numeric id (2 before 10).
        assertEquals(listOf("3", "2", "10"), sorted.map { it.id })
    }

    @Test
    fun isAfterAdvancesPastCursorAcrossNameTie() {
        val after = ContactCursor("Bob", "2")
        assertFalse(contactIsAfter(row("2", "Bob"), after)) // the cursor row itself is not "after"
        assertTrue(contactIsAfter(row("10", "Bob"), after)) // same name, larger id
        assertTrue(contactIsAfter(row("1", "Carol"), after)) // later name
        assertFalse(contactIsAfter(row("99", "Alice"), after)) // earlier name
    }

    // ---- search predicate -----------------------------------------------------------------------

    @Test
    fun emptyQueryMatchesEverything() {
        assertTrue(contactMatchesQuery(row("1", "Anyone"), ""))
        assertTrue(contactMatchesQuery(row("1", ""), "   "))
    }

    @Test
    fun queryMatchesNameOrgEmailAndPhone() {
        val r = row(
            "1", "Alice Anderson",
            phones = listOf(ContactFieldData("mobile", "+1 (555) 123-4567")),
            emails = listOf(ContactFieldData("work", "alice@corp.example")),
            org = "Corp Industries",
        )
        assertTrue("name substring", contactMatchesQuery(r, "ander"))
        assertTrue("case-insensitive name", contactMatchesQuery(r, "ALICE"))
        assertTrue("org substring", contactMatchesQuery(r, "industr"))
        assertTrue("email substring", contactMatchesQuery(r, "alice@corp"))
        assertTrue("digits-only phone match ignores separators", contactMatchesQuery(r, "5551234"))
        assertFalse("no match", contactMatchesQuery(r, "zzzz"))
    }

    // ---- search + paging over aggregated rows (the real ContactsContractSource search path) ------

    @Test
    fun pageContactRowsMatchesEmailOnlyAndOrgOnlyQueries() {
        // Rows whose display name + phone do NOT contain the query — so a name+number provider filter
        // (CONTENT_FILTER_URI) would MISS them. They match ONLY on email / org, proving the honest
        // post-filter path (shared by ContactsContractSource.page) actually serves email/org search.
        val emailOnly = row(
            "1", "Zed Zephyr",
            phones = listOf(ContactFieldData("mobile", "555-0000")),
            emails = listOf(ContactFieldData("work", "hidden@corp.example")),
        )
        val orgOnly = row(
            "2", "Yara Young",
            phones = listOf(ContactFieldData("mobile", "555-1111")),
            org = "Acme Industries",
        )
        val noise = row("3", "Wally West", phones = listOf(ContactFieldData("mobile", "555-2222")))
        val all = listOf(emailOnly, orgOnly, noise)

        val emailHit = pageContactRows(all, ContactQuery(limit = 10, query = "corp.example", after = null))
        assertEquals("email-only query returns the match on the real path", listOf("1"), emailHit.map { it.id })

        val orgHit = pageContactRows(all, ContactQuery(limit = 10, query = "industries", after = null))
        assertEquals("org-only query returns the match on the real path", listOf("2"), orgHit.map { it.id })
    }

    @Test
    fun pageContactRowsFiltersBeforeCursorAndLimitAndDropsAvatars() {
        val all = listOf(
            row("1", "Corp Alice", org = "Corp", avatar = ByteArray(4) { 1 }),
            row("2", "Corp Bob", org = "Corp", avatar = ByteArray(4) { 2 }),
            row("3", "Corp Carol", org = "Corp", avatar = ByteArray(4) { 3 }),
            row("4", "Unrelated", org = "Other"),
        )
        // Filter (org=Corp) applies BEFORE the limit: a limit of 2 pages the 3 matches, not the 4 rows.
        val page1 = pageContactRows(all, ContactQuery(limit = 2, query = "corp", after = null))
        assertEquals(listOf("Corp Alice", "Corp Bob"), page1.map { it.displayName })
        assertTrue("LIST rows carry no avatar", page1.all { it.avatarJpeg == null })
        val next = ContactCursor(page1.last().displayName, page1.last().id)
        val page2 = pageContactRows(all, ContactQuery(limit = 2, query = "corp", after = next))
        assertEquals(listOf("Corp Carol"), page2.map { it.displayName })
    }

    // ---- row -> proto + avatar budget -----------------------------------------------------------

    @Test
    fun contactMappingCarriesAllFields() {
        val r = row(
            "7", "Bob Baker",
            phones = listOf(ContactFieldData("home", "555-0001"), ContactFieldData("work", "555-0002")),
            emails = listOf(ContactFieldData("", "bob@x.example")),
            org = "Bakery",
        )
        val c = contactOf(r)
        assertEquals("7", c.id)
        assertEquals("Bob Baker", c.displayName)
        assertEquals(listOf("555-0001", "555-0002"), c.phonesList.map { it.value })
        assertEquals(listOf("home", "work"), c.phonesList.map { it.label })
        assertEquals("bob@x.example", c.emailsList.single().value)
        assertEquals("Bakery", c.org)
        assertTrue("no avatar => avatar_thumb omitted", c.avatarThumb.isEmpty)
    }

    @Test
    fun avatarWithinBudgetIsCarriedOverBudgetIsOmitted() {
        val inBudget = contactOf(row("1", "A", avatar = ByteArray(CONTACT_AVATAR_MAX_BYTES) { 1 }))
        assertEquals(CONTACT_AVATAR_MAX_BYTES, inBudget.avatarThumb.size())

        val overBudget = contactOf(row("2", "B", avatar = ByteArray(CONTACT_AVATAR_MAX_BYTES + 1) { 2 }))
        assertTrue("an over-budget avatar must be omitted", overBudget.avatarThumb.isEmpty)

        val emptyAvatar = contactOf(row("3", "C", avatar = ByteArray(0)))
        assertTrue(emptyAvatar.avatarThumb.isEmpty)
    }

    @Test
    fun bodyCasesOwnedAreExactlyTheFourContactCases() {
        assertEquals(
            setOf(
                app.compote.protocol.gen.Envelope.BodyCase.CONTACTS_REQUEST,
                app.compote.protocol.gen.Envelope.BodyCase.CONTACTS_LIST,
                app.compote.protocol.gen.Envelope.BodyCase.CONTACT_REQUEST,
                app.compote.protocol.gen.Envelope.BodyCase.CONTACT_DETAIL,
            ),
            CONTACTS_BODY_CASES,
        )
    }
}
