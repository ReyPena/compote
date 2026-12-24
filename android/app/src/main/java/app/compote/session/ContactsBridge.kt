package app.compote.session

import android.content.ContentUris
import android.content.Context
import android.content.res.Resources
import android.database.Cursor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.provider.ContactsContract
import android.provider.ContactsContract.CommonDataKinds.Email
import android.provider.ContactsContract.CommonDataKinds.Organization
import android.provider.ContactsContract.CommonDataKinds.Phone
import app.compote.protocol.gen.Envelope
import java.io.ByteArrayOutputStream
import java.util.Locale

/**
 * The process-wide seam joining the contacts actors: the [app.compote.pairing.PairingViewModel] (live
 * session send + `contacts` capability state) and the [ContactsPlugin] on the session reader thread
 * (inbound Contact* requests). All logic lives in the injectable, Android-free [ContactsController];
 * this object only supplies the Android piece — a [ContactsContractSource] over the
 * [android.content.ContentResolver].
 *
 * Contacts is NOT flavor-gated (READ_CONTACTS is not a Google-Play-restricted permission, unlike SMS),
 * so this lives in `src/main` and ships in both flavors.
 *
 * Gating: the controller serves ONLY while `contacts` is enabled (toggle on AND READ_CONTACTS granted)
 * AND a session is live; a disconnect clears the session so nothing more is served. Threading:
 * [onInboundFrame] arrives on the reader thread and is handed straight to the controller, which offloads
 * every provider read + reply to its own workers (off main, bounded memory).
 *
 * PRIVACY: holds no contacts at rest; logs NOTHING — no name / number / email / org ever surfaces here.
 */
public object ContactsBridge {
    @Volatile private var controller: ContactsController? = null

    /** MainActivity.onCreate: build the controller once over the app context (idempotent). Main thread. */
    public fun init(context: Context) {
        if (controller != null) return
        val ctx = context.applicationContext
        controller = ContactsController(source = ContactsContractSource(ctx))
    }

    /** VM: adopt the live session sender on connect, or clear it (null) on disconnect/drop/teardown. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        controller?.setSession(send)
    }

    /** VM: the `contacts` capability is enabled (toggle on AND READ_CONTACTS granted). */
    public fun setCapabilityEnabled(enabled: Boolean) {
        controller?.setCapabilityEnabled(enabled)
    }

    /** Plugin: an inbound Contact* frame off the session reader thread → hand to the controller. */
    public fun onInboundFrame(envelope: Envelope) {
        controller?.onInboundFrame(envelope)
    }

    /** Test/reset hook. */
    internal fun reset() {
        controller?.setSession(null)
        controller = null
    }
}

/** Fields the bridge aggregates for one contact from the Data table (before the avatar is attached). */
private data class ContactFields(
    val phones: List<ContactFieldData>,
    val emails: List<ContactFieldData>,
    val org: String,
)

/**
 * [ContactSource] over `ContactsContract` (Contacts + Data). Enumerates contacts alphabetically by
 * display name with an opaque (name, id) cursor, aggregates each contact's phones/emails/org from the
 * Data table in ONE batch query per page, and for a detail request attaches a small downscaled avatar
 * within the budget. Each `id` is the ContactsContract contact id string — opaque to the Mac, never a
 * filesystem path.
 *
 * READ-ONLY: this only ever reads the provider; it holds no CONTACTS write permission and performs no
 * insert/update/delete. PRIVACY: no name / number / email / org is ever logged; the avatar is decoded
 * downscaled (inSampleSize), never a full-res bitmap into RAM.
 */
public class ContactsContractSource(private val context: Context) : ContactSource {

    private val contacts = ContactsContract.Contacts.CONTENT_URI
    private val data = ContactsContract.Data.CONTENT_URI
    private val nameIdSort =
        "${ContactsContract.Contacts.DISPLAY_NAME_PRIMARY} COLLATE NOCASE ASC, ${ContactsContract.Contacts._ID} ASC"

    /**
     * A per-session snapshot of every contact's text fields (id/name/phones/emails/org, no avatar),
     * kept alive briefly (see [SNAPSHOT_TTL_MS]). P2-7/P2-8: browse paging and per-keystroke search
     * both serve from this ONE scan instead of re-reading the whole Contacts + Data tables per request
     * (search was a full re-scan per keystroke; plain paging was O(N²) across pages). The snapshot is
     * fed to the exact shared [pageContactRows] filter, so name/number/email/org search semantics are
     * IDENTICAL to before (no test-vs-prod skew). PRIVACY: transient in RAM only — never persisted at
     * rest; the controller stops calling [page] and calls [clear] the moment `contacts` is disabled /
     * the session drops.
     */
    private class Snapshot(val rows: List<ContactRow>, val loadedAtMs: Long)

    @Volatile private var snapshot: Snapshot? = null

    /**
     * SEARCH + browse (§8.10) over a per-session [Snapshot]: both paths delegate to the shared
     * [pageContactRows] (search filter + stable (name,id) cursor + limit), so email/org matches — which
     * a name+number `CONTENT_FILTER_URI` misses — keep working exactly as the tests assert.
     */
    override fun page(query: ContactQuery): List<ContactRow> = pageContactRows(snapshotRows(), query)

    override fun clear() { snapshot = null }

    /** The cached full-book snapshot, refreshed once its [SNAPSHOT_TTL_MS] elapses. */
    private fun snapshotRows(): List<ContactRow> {
        val now = System.currentTimeMillis()
        snapshot?.let { if (now - it.loadedAtMs < SNAPSHOT_TTL_MS) return it.rows }
        val rows = loadAllContactRows()
        snapshot = Snapshot(rows, now)
        return rows
    }

    /** Read every contact's (id, name) once and aggregate ALL fields in ONE Data query (no per-request
     *  or per-page re-scan). Text-only, avatar-free — LIST rows carry no avatar. */
    private fun loadAllContactRows(): List<ContactRow> {
        val resolver = context.contentResolver
        val projection = arrayOf(
            ContactsContract.Contacts._ID,
            ContactsContract.Contacts.DISPLAY_NAME_PRIMARY,
        )
        val names = LinkedHashMap<String, String>()
        resolver.query(contacts, projection, null, null, nameIdSort)?.use { c ->
            val idI = c.getColumnIndexOrThrow(ContactsContract.Contacts._ID)
            val nameI = c.getColumnIndex(ContactsContract.Contacts.DISPLAY_NAME_PRIMARY)
            while (c.moveToNext()) {
                val id = c.getLong(idI).toString()
                if (id !in names) names[id] = stringOrEmpty(c, nameI)
            }
        }
        if (names.isEmpty()) return emptyList()
        val fields = aggregateFields(null) // null => aggregate the whole book in ONE Data query
        return names.map { (id, name) ->
            val f = fields[id]
            ContactRow(id, name, f?.phones ?: emptyList(), f?.emails ?: emptyList(), f?.org ?: "", null)
        }
    }

    override fun detail(id: String): ContactRow? {
        val resolver = context.contentResolver
        val contactId = id.toLongOrNull() ?: return null
        val uri = ContentUris.withAppendedId(contacts, contactId)
        val name = resolver.query(
            uri,
            arrayOf(ContactsContract.Contacts.DISPLAY_NAME_PRIMARY),
            null,
            null,
            null,
        )?.use { c -> if (c.moveToFirst()) stringOrEmpty(c, 0) else null } ?: return null
        val f = aggregateFields(listOf(id))[id]
        return ContactRow(
            id = id,
            displayName = name,
            phones = f?.phones ?: emptyList(),
            emails = f?.emails ?: emptyList(),
            org = f?.org ?: "",
            avatarJpeg = loadAvatar(contactId),
        )
    }

    /**
     * Aggregate phones/emails/org in ONE Data query (no N+1). [ids] scopes the query to a page's
     * contacts; passing `null` aggregates the WHOLE book in a single query (the search path, which needs
     * every contact's fields to post-filter on email/org).
     */
    private fun aggregateFields(ids: List<String>?): Map<String, ContactFields> {
        if (ids != null && ids.isEmpty()) return emptyMap()
        val resolver = context.contentResolver
        val res = context.resources
        val phones = HashMap<String, MutableList<ContactFieldData>>()
        val emails = HashMap<String, MutableList<ContactFieldData>>()
        val orgs = HashMap<String, String>()
        val projection = arrayOf(
            ContactsContract.Data.CONTACT_ID,
            ContactsContract.Data.MIMETYPE,
            ContactsContract.Data.DATA1, // number / address / company
            ContactsContract.Data.DATA2, // type (int)
            ContactsContract.Data.DATA3, // custom label
        )
        val mimeTypes = arrayOf(
            Phone.CONTENT_ITEM_TYPE,
            Email.CONTENT_ITEM_TYPE,
            Organization.CONTENT_ITEM_TYPE,
        )
        val selection: String
        val args: Array<String>
        if (ids == null) {
            selection = "${ContactsContract.Data.MIMETYPE} IN (?,?,?)"
            args = mimeTypes
        } else {
            val placeholders = ids.joinToString(",") { "?" }
            selection = "${ContactsContract.Data.CONTACT_ID} IN ($placeholders) AND ${ContactsContract.Data.MIMETYPE} IN (?,?,?)"
            args = ids.toTypedArray() + mimeTypes
        }
        resolver.query(data, projection, selection, args, null)?.use { c ->
            val cidI = c.getColumnIndexOrThrow(ContactsContract.Data.CONTACT_ID)
            val mimeI = c.getColumnIndexOrThrow(ContactsContract.Data.MIMETYPE)
            val d1I = c.getColumnIndex(ContactsContract.Data.DATA1)
            val d2I = c.getColumnIndex(ContactsContract.Data.DATA2)
            val d3I = c.getColumnIndex(ContactsContract.Data.DATA3)
            while (c.moveToNext()) {
                val cid = c.getLong(cidI).toString()
                val value = stringOrEmpty(c, d1I)
                if (value.isEmpty()) continue
                when (stringOrEmpty(c, mimeI)) {
                    Phone.CONTENT_ITEM_TYPE ->
                        phones.getOrPut(cid) { ArrayList() }.add(ContactFieldData(phoneLabel(res, c, d2I, d3I), value))
                    Email.CONTENT_ITEM_TYPE ->
                        emails.getOrPut(cid) { ArrayList() }.add(ContactFieldData(emailLabel(res, c, d2I, d3I), value))
                    Organization.CONTENT_ITEM_TYPE ->
                        if (!orgs.containsKey(cid)) orgs[cid] = value
                }
            }
        }
        val keys = ids ?: (phones.keys + emails.keys + orgs.keys)
        val out = HashMap<String, ContactFields>(keys.size)
        for (id in keys) {
            out[id] = ContactFields(phones[id] ?: emptyList(), emails[id] ?: emptyList(), orgs[id] ?: "")
        }
        return out
    }

    /** A bounded, downscaled JPEG avatar for [contactId] within the budget, or null (Mac shows a monogram). */
    private fun loadAvatar(contactId: Long): ByteArray? {
        val uri = ContentUris.withAppendedId(contacts, contactId)
        val bitmap = runCatching {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            ContactsContract.Contacts.openContactPhotoInputStream(context.contentResolver, uri, true)?.use {
                BitmapFactory.decodeStream(it, null, bounds)
            } ?: return null
            val sample = thumbnailSampleSize(bounds.outWidth, bounds.outHeight, CONTACT_AVATAR_MAX_EDGE)
            val opts = BitmapFactory.Options().apply { inSampleSize = sample }
            ContactsContract.Contacts.openContactPhotoInputStream(context.contentResolver, uri, true)?.use {
                BitmapFactory.decodeStream(it, null, opts)
            }
        }.getOrNull() ?: return null
        return try {
            encodeAvatarWithinBudget(bitmap)
        } finally {
            bitmap.recycle()
        }
    }

    /** Downscale to [CONTACT_AVATAR_MAX_EDGE] then JPEG-compress, dropping quality until within budget. */
    private fun encodeAvatarWithinBudget(src: Bitmap): ByteArray? {
        val (tw, th) = thumbnailTargetSize(src.width, src.height, CONTACT_AVATAR_MAX_EDGE)
        val scaled = if (tw != src.width || th != src.height) {
            Bitmap.createScaledBitmap(src, maxOf(1, tw), maxOf(1, th), true)
        } else {
            src
        }
        try {
            var quality = 80
            do {
                val out = ByteArrayOutputStream(CONTACT_AVATAR_MAX_BYTES)
                scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)
                val bytes = out.toByteArray()
                if (bytes.size <= CONTACT_AVATAR_MAX_BYTES) return bytes
                quality -= 15
            } while (quality >= 30)
            return null // still over budget → omitted (never a full-res image on the wire)
        } finally {
            if (scaled !== src) scaled.recycle()
        }
    }

    private fun phoneLabel(res: Resources, c: Cursor, typeI: Int, labelI: Int): String {
        val custom = stringOrEmpty(c, labelI)
        if (custom.isNotEmpty()) return custom
        val type = if (typeI >= 0 && !c.isNull(typeI)) c.getInt(typeI) else Phone.TYPE_OTHER
        return runCatching { Phone.getTypeLabel(res, type, "").toString() }.getOrDefault("").lowercase(Locale.ROOT)
    }

    private fun emailLabel(res: Resources, c: Cursor, typeI: Int, labelI: Int): String {
        val custom = stringOrEmpty(c, labelI)
        if (custom.isNotEmpty()) return custom
        val type = if (typeI >= 0 && !c.isNull(typeI)) c.getInt(typeI) else Email.TYPE_OTHER
        return runCatching { Email.getTypeLabel(res, type, "").toString() }.getOrDefault("").lowercase(Locale.ROOT)
    }

    private fun stringOrEmpty(c: Cursor, i: Int): String = if (i >= 0 && !c.isNull(i)) c.getString(i) ?: "" else ""

    private companion object {
        /** How long a per-session contact [Snapshot] serves before a re-scan. Short enough that a
         *  contact edit shows up promptly, long enough to coalesce a burst of keystrokes/pages. */
        const val SNAPSHOT_TTL_MS = 5_000L
    }
}
