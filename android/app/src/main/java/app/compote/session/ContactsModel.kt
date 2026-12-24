package app.compote.session

import app.compote.protocol.gen.Contact
import app.compote.protocol.gen.ContactDetail
import app.compote.protocol.gen.ContactField
import app.compote.protocol.gen.ContactsList
import app.compote.protocol.gen.Envelope
import com.google.protobuf.ByteString
import java.nio.charset.StandardCharsets
import java.util.Base64
import java.util.Locale

/**
 * Pure, Android-free model + seams for the phone's CONTACTS feature (read-only browse + search;
 * PROTOCOL.md §8.10). The Mac drives everything: it pages the phone's contact book alphabetically,
 * optionally filters with a search query, and pulls one contact's full detail. Everything here is
 * JVM-testable with a fake [ContactSource]; the real `ContactsContract` (Contacts + Data) wiring lives
 * in [ContactsBridge]. This is READ-ONLY: there is NO Mac → phone create/edit/delete and no CONTACTS
 * write permission is ever requested.
 *
 * The phone is ALSO the name-resolution source the SMS/notification plugins optionally call (via
 * [ContactsNameResolver] / `PhoneLookup`, contacts-optional) — that seam is independent of this plugin
 * but shares the same provider + `contacts` grant.
 *
 * PRIVACY: the contact book is SENSITIVE PII. Names / numbers / emails / org ride ONLY the encrypted
 * session while `contacts` is enabled; nothing here caches them at rest and NOTHING ever logs a name /
 * number / email / org — only opaque ids + counts are ever safe to surface, and this pure layer logs
 * nothing at all.
 */

/** Paging bounds: the phone clamps an over-large / unset `limit` so a page can't be abused to exfiltrate. */
public const val CONTACT_PAGE_DEFAULT: Int = 100
public const val CONTACT_PAGE_MAX: Int = 300

/** Avatar budget (§8.10): modest long edge + a small JPEG ceiling so a detail frame stays bounded. An
 *  over-budget or absent avatar is OMITTED (the Mac falls back to a monogram) — never a full-res image. */
public const val CONTACT_AVATAR_MAX_EDGE: Int = 96
// SEND budget is ~16 KB here; the macOS RECEIVE cap (ContactsModel.swift `maxAvatarBytes`) is
// deliberately looser at 64 KB (slack). Don't "fix" them to match — tightening the Mac to 16 KB would
// start dropping legitimate avatars, and raising this would blow the per-frame budget.
public const val CONTACT_AVATAR_MAX_BYTES: Int = 16 * 1024 // ~16 KB

/** One labeled value on a contact (a phone number or an email address), as the [ContactSource] returns it. */
public data class ContactFieldData(val label: String, val value: String)

/**
 * One contact aggregated from the phone's contact book — the JVM-testable shape a [ContactSource]
 * returns. [id] is an opaque phone-local handle (a ContactsContract contact id), NEVER a filesystem
 * path. [avatarJpeg] is null for a LIST row (light pages) and, for a DETAIL row, a small downscaled
 * JPEG within [CONTACT_AVATAR_MAX_BYTES] or null (omitted).
 */
public data class ContactRow(
    val id: String,
    val displayName: String,
    val phones: List<ContactFieldData>,
    val emails: List<ContactFieldData>,
    val org: String,
    val avatarJpeg: ByteArray? = null,
)

/**
 * The opaque paging continuation: the (displayName, id) of the last item of a page. The next page
 * returns contacts strictly AFTER this alphabetically (displayName asc case-insensitive, id asc
 * tiebreak), so paging is stable across name ties.
 */
public data class ContactCursor(val displayName: String, val id: String)

/** A resolved query for one page: at most [limit], strictly after [after] (null => first page), filtered
 *  by [query] (empty => all contacts). Alphabetical by display name. */
public data class ContactQuery(val limit: Int, val query: String, val after: ContactCursor?)

/**
 * The narrow seam over the Android contacts provider so the [ContactsController] is JVM-testable with a
 * fake. All calls run off the caller's thread (the controller offloads them). Implementations MUST NOT
 * log a name / number / email / org, MUST NOT cache contacts at rest, and MUST bound memory (avatars are
 * decoded downscaled within the budget, never a full-res bitmap).
 */
public interface ContactSource {
    /** A page of contacts, alphabetical by display name, honoring [ContactQuery] (limit + cursor +
     *  search). LIST rows carry no avatar (light pages). */
    public fun page(query: ContactQuery): List<ContactRow>

    /** The full detail for one contact [id] (all phones/emails/org + an optional bounded avatar), or
     *  null if the id is unknown. */
    public fun detail(id: String): ContactRow?

    /** Drop any contact data kept in memory: contacts were switched off or the session ended. */
    public fun clear() {}
}

/** The Envelope body cases the [ContactsPlugin] OWNS (PROTOCOL.md §8.10, Envelope fields 45-48). */
public val CONTACTS_BODY_CASES: Set<Envelope.BodyCase> = setOf(
    Envelope.BodyCase.CONTACTS_REQUEST,
    Envelope.BodyCase.CONTACTS_LIST,
    Envelope.BodyCase.CONTACT_REQUEST,
    Envelope.BodyCase.CONTACT_DETAIL,
)

/** Clamp a requested page size to `[1, CONTACT_PAGE_MAX]`, defaulting an unset/absurd value. Pure. */
public fun clampContactLimit(requested: Int): Int = when {
    requested <= 0 -> CONTACT_PAGE_DEFAULT
    requested > CONTACT_PAGE_MAX -> CONTACT_PAGE_MAX
    else -> requested
}

/** Encode a [ContactCursor] to an opaque wire string (base64 of `id\ndisplayName`). Pure. The numeric
 *  id is placed FIRST so a display name containing a newline can't corrupt the split on decode. */
public fun encodeContactCursor(cursor: ContactCursor): String {
    val raw = "${cursor.id}\n${cursor.displayName}".toByteArray(StandardCharsets.UTF_8)
    return Base64.getUrlEncoder().withoutPadding().encodeToString(raw)
}

/** Decode an opaque cursor produced by [encodeContactCursor]; null on empty/malformed (=> first page). */
public fun decodeContactCursor(encoded: String): ContactCursor? {
    if (encoded.isEmpty()) return null
    return runCatching {
        val raw = String(Base64.getUrlDecoder().decode(encoded), StandardCharsets.UTF_8)
        val nl = raw.indexOf('\n')
        if (nl < 0) return null
        ContactCursor(id = raw.substring(0, nl), displayName = raw.substring(nl + 1))
    }.getOrNull()
}

/**
 * The `next_cursor` for a page: empty when the page under-filled [limit] (end of the contact book),
 * else the last row's (displayName, id) so the Mac can ask for the following page. Pure.
 */
public fun nextContactCursor(rows: List<ContactRow>, limit: Int): String =
    if (rows.size < limit || rows.isEmpty()) "" else encodeContactCursor(ContactCursor(rows.last().displayName, rows.last().id))

/**
 * The case-insensitive alphabetical order over contacts: display name (case-folded) then id, matching
 * the phone's `DISPLAY_NAME_PRIMARY COLLATE NOCASE, _ID` query order. Pure so the paging/cursor math is
 * testable without a device. Ids are compared numerically when both parse (matching the provider's
 * INTEGER `_ID` order), else lexicographically.
 */
public val contactAlphabetical: Comparator<ContactRow> =
    Comparator<ContactRow> { a, b ->
        val n = a.displayName.lowercase(Locale.ROOT).compareTo(b.displayName.lowercase(Locale.ROOT))
        if (n != 0) n else compareContactId(a.id, b.id)
    }

/** True iff [row] sorts strictly AFTER [after] in [contactAlphabetical] order (the next-page predicate). */
public fun contactIsAfter(row: ContactRow, after: ContactCursor): Boolean {
    val rk = row.displayName.lowercase(Locale.ROOT)
    val ak = after.displayName.lowercase(Locale.ROOT)
    val n = rk.compareTo(ak)
    return n > 0 || (n == 0 && compareContactId(row.id, after.id) > 0)
}

private fun compareContactId(a: String, b: String): Int {
    val la = a.toLongOrNull()
    val lb = b.toLongOrNull()
    return if (la != null && lb != null) la.compareTo(lb) else a.compareTo(b)
}

/**
 * The search predicate over one contact (PROTOCOL.md §8.10 `ContactsRequest.query`): a blank query
 * matches all; otherwise a case-insensitive substring match against the display name, org, any email,
 * or any phone value — plus a digits-only match on phone numbers so a query typed with/without
 * separators still finds a number. Pure so the search semantics are testable without a device.
 */
public fun contactMatchesQuery(row: ContactRow, query: String): Boolean {
    val q = query.trim().lowercase(Locale.ROOT)
    if (q.isEmpty()) return true
    if (row.displayName.lowercase(Locale.ROOT).contains(q)) return true
    if (row.org.lowercase(Locale.ROOT).contains(q)) return true
    if (row.emails.any { it.value.lowercase(Locale.ROOT).contains(q) }) return true
    if (row.phones.any { it.value.lowercase(Locale.ROOT).contains(q) }) return true
    val qDigits = query.filter(Char::isDigit)
    if (qDigits.isNotEmpty() && row.phones.any { it.value.filter(Char::isDigit).contains(qDigits) }) return true
    return false
}

/**
 * Apply §8.10 search + stable paging to a set of ALREADY-AGGREGATED rows (id/name/phones/emails/org).
 * Keeps rows matching [ContactQuery.query] via [contactMatchesQuery] (name/phone/email/org + digits),
 * orders them [contactAlphabetical], drops everything up to [ContactQuery.after], and takes at most
 * [ContactQuery.limit]. The match runs BEFORE the cursor/limit so email/org matches — which the
 * provider's name+number `CONTENT_FILTER_URI` misses — are honored and paging stays stable. LIST rows
 * carry no avatar, so any avatar is dropped. Pure: this is the exact search path
 * [ContactsContractSource.page] runs, so the on-device search matches the tests (no test-vs-prod skew).
 */
public fun pageContactRows(all: List<ContactRow>, query: ContactQuery): List<ContactRow> =
    all.asSequence()
        .filter { contactMatchesQuery(it, query.query) }
        .sortedWith(contactAlphabetical)
        .filter { row -> query.after?.let { contactIsAfter(row, it) } ?: true }
        .take(query.limit)
        .map { if (it.avatarJpeg == null) it else it.copy(avatarJpeg = null) }
        .toList()

/** Map a [ContactFieldData] to the wire [ContactField]. Pure. */
public fun contactFieldOf(field: ContactFieldData): ContactField =
    ContactField.newBuilder().setLabel(field.label).setValue(field.value).build()

/**
 * Map a [ContactRow] to the wire [Contact]. The avatar is attached ONLY when present AND within
 * [CONTACT_AVATAR_MAX_BYTES] — an over-budget or absent avatar is OMITTED (the Mac shows a monogram),
 * so a detail frame can never be blown out by a full-res image. Pure.
 */
public fun contactOf(row: ContactRow): Contact {
    val builder = Contact.newBuilder()
        .setId(row.id)
        .setDisplayName(row.displayName)
        .addAllPhones(row.phones.map(::contactFieldOf))
        .addAllEmails(row.emails.map(::contactFieldOf))
        .setOrg(row.org)
    val avatar = row.avatarJpeg
    if (avatar != null && avatar.isNotEmpty() && avatar.size <= CONTACT_AVATAR_MAX_BYTES) {
        builder.setAvatarThumb(ByteString.copyFrom(avatar))
    }
    return builder.build()
}

/** Build the [ContactsList] reply Envelope for a page. Pure. */
public fun contactsListEnvelope(contacts: List<Contact>, nextCursor: String): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setContactsList(ContactsList.newBuilder().addAllContacts(contacts).setNextCursor(nextCursor))
        .build()

/** Build the [ContactDetail] reply Envelope for one contact. Pure. */
public fun contactDetailEnvelope(contact: Contact): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setContactDetail(ContactDetail.newBuilder().setContact(contact))
        .build()
