package app.compote.transport

import app.compote.protocol.gen.Contact
import app.compote.protocol.gen.ContactDetail
import app.compote.protocol.gen.ContactField
import app.compote.protocol.gen.ContactsList
import app.compote.protocol.gen.Envelope
import com.google.protobuf.ByteString
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import java.awt.image.BufferedImage
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import javax.imageio.ImageIO
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Cross-language interop rig, Phase G (`tools/interop/run-interop.sh`): the JVM side plays the
 * mutual-TLS **server** in the phone role; the real Swift `CompoteTransport` client
 * (`InteropContactsClientTests.swift`) is the Mac. Proves the contacts browse/search/detail flow
 * (PROTOCOL.md §8.10, ContactsRequest…ContactDetail) interoperates over the encrypted TLS session,
 * all on ONE connection:
 *
 *   G1 list   — Swift sends ContactsRequest{cursor="",query=""}; JVM answers ContactsList with a
 *               FIXED in-memory fake set, alphabetical by display_name, + a non-empty next_cursor.
 *   G2 search — Swift sends ContactsRequest{query="clark"}; JVM answers a FILTERED ContactsList (the
 *               fixed subset whose display_name matches the query, case-insensitive substring).
 *   G3 detail — Swift sends ContactRequest{id}; JVM answers ContactDetail with all phones/emails/org
 *               and a small real (ImageIO-encoded) JPEG avatar_thumb within the <= 16 KiB budget.
 *
 * Fixtures are entirely in-memory (NO ContactsContract, NO app-module ContactsController) — the goal
 * is wire/round-trip parity. Gated on `COMPOTE_INTEROP_DIR` so it is inert under a normal
 * `./gradlew :core:transport:test`.
 */
@EnabledIfEnvironmentVariable(named = "COMPOTE_INTEROP_DIR", matches = ".+")
class InteropContactsServerTest {

    private val serverId = "jvm-contacts-server"
    private val clientId = "swift-contacts-client"

    // avatar_thumb budget (PROTOCOL.md §8.10: small downscaled JPEG, payload <= ~16 KB).
    private val avatarBudget = 16 * 1024

    private fun log(msg: String) = println("[jvm-contacts] $msg")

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

    /** A real, decodable JPEG (never hand-rolled bytes) whose long edge <= 96 keeps it well under budget. */
    private fun makeJpeg(w: Int, h: Int, seed: Int): ByteArray {
        val img = BufferedImage(w, h, BufferedImage.TYPE_INT_RGB)
        for (y in 0 until h) for (x in 0 until w) {
            val r = (x * 7 + seed) and 0xFF
            val g = (y * 5 + seed) and 0xFF
            val bl = ((x + y) * 3 + seed) and 0xFF
            img.setRGB(x, y, (r shl 16) or (g shl 8) or bl)
        }
        val baos = ByteArrayOutputStream()
        require(ImageIO.write(img, "jpg", baos)) { "no JPEG writer available" }
        return baos.toByteArray()
    }

    // Fixed fake contact book — MUST stay in lock-step with the Swift client's expectations.
    private data class Field(val label: String, val value: String)
    private data class Fixture(
        val id: String, val displayName: String, val org: String,
        val phones: List<Field>, val emails: List<Field>, val avatarSeed: Int,
    )

    // Intentionally supplied OUT of alphabetical order so the sort is a real assertion.
    private val book = listOf(
        Fixture(
            "c-3", "Carol Clark", "Initech",
            phones = listOf(Field("work", "+15553330001")),
            emails = listOf(Field("work", "carol@initech.example")),
            avatarSeed = 91,
        ),
        Fixture(
            "c-1", "Alice Anderson", "Acme Corp",
            phones = listOf(Field("mobile", "+15551110001"), Field("home", "+15551110002")),
            emails = listOf(Field("work", "alice@acme.example")),
            avatarSeed = 37,
        ),
        Fixture(
            "c-2", "Bob Baker", "Globex",
            phones = listOf(Field("mobile", "+15552220001")),
            emails = listOf(Field("personal", "bob@globex.example")),
            avatarSeed = 64,
        ),
    )

    private fun toProto(fx: Fixture, withAvatar: Boolean): Contact {
        val b = Contact.newBuilder()
            .setId(fx.id).setDisplayName(fx.displayName).setOrg(fx.org)
        fx.phones.forEach { b.addPhones(ContactField.newBuilder().setLabel(it.label).setValue(it.value)) }
        fx.emails.forEach { b.addEmails(ContactField.newBuilder().setLabel(it.label).setValue(it.value)) }
        if (withAvatar) {
            val jpeg = makeJpeg(w = 96, h = 96, seed = fx.avatarSeed)
            require(jpeg.size <= avatarBudget) { "avatar for ${fx.id} over budget: ${jpeg.size}" }
            b.setAvatarThumb(ByteString.copyFrom(jpeg))
        }
        return b.build()
    }

    @Test
    fun contactsListSearchDetail() {
        val dir = File(System.getenv("COMPOTE_INTEROP_DIR"))
        require(dir.isDirectory) { "COMPOTE_INTEROP_DIR is not a directory: $dir" }

        // Mutual-TLS 1.3 server pinned to the Swift client cert (mirrors Phase F).
        val identity = DeviceIdentity.generate(deviceId = serverId)
        writeAtomic(File(dir, "jvm-contacts-cert.der"), identity.certificate.encoded)
        val swiftDer = waitForFile(File(dir, "swift-contacts-cert.der"), 120_000)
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
        writeAtomic(File(dir, "jvm-contacts-port.txt"), port.toString().toByteArray())

        var listIds = ""
        var listCursor = ""
        var searchQuery = ""
        var searchIds = ""
        var detailId = ""
        var detailPhones = 0
        var detailEmails = 0
        var detailOrg = ""
        var avatarBytes = 0

        ss.use {
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val ch = StreamFrameChannel(socket.inputStream, socket.outputStream)

                // --- G1: ContactsRequest{query=""} -> ContactsList (alphabetical by display_name) --
                val listReq = ch.receive() ?: error("no ContactsRequest on the session")
                require(listReq.hasContactsRequest()) { "expected ContactsRequest, got ${listReq.bodyCase}" }
                require(listReq.contactsRequest.query.isEmpty()) { "G1 must be the unfiltered list request" }
                val sorted = book.sortedBy { it.displayName.lowercase() } // alphabetical by display_name
                listCursor = "contacts-cursor-${sorted.last().id}"
                val listing = ContactsList.newBuilder().setNextCursor(listCursor)
                sorted.forEach { listing.addContacts(toProto(it, withAvatar = false)) }
                ch.send(Envelope.newBuilder().setProtocolVersion(1).setContactsList(listing).build())
                listIds = sorted.joinToString(",") { it.id }
                log("G1: replied ContactsList (${sorted.size} contacts, alphabetical, next_cursor=$listCursor)")

                // --- G2: ContactsRequest{query="..."} -> filtered ContactsList --------------------
                val searchReq = ch.receive() ?: error("no search ContactsRequest on the session")
                require(searchReq.hasContactsRequest()) { "expected ContactsRequest, got ${searchReq.bodyCase}" }
                searchQuery = searchReq.contactsRequest.query
                require(searchQuery.isNotEmpty()) { "G2 must carry a non-empty query" }
                val q = searchQuery.lowercase()
                val matches = book
                    .filter { it.displayName.lowercase().contains(q) }
                    .sortedBy { it.displayName.lowercase() }
                val filtered = ContactsList.newBuilder().setNextCursor("")
                matches.forEach { filtered.addContacts(toProto(it, withAvatar = false)) }
                ch.send(Envelope.newBuilder().setProtocolVersion(1).setContactsList(filtered).build())
                searchIds = matches.joinToString(",") { it.id }
                log("G2: query='$searchQuery' -> filtered ContactsList (${matches.size} match: $searchIds)")

                // --- G3: ContactRequest{id} -> ContactDetail (all fields + avatar within budget) --
                val detailReq = ch.receive() ?: error("no ContactRequest on the session")
                require(detailReq.hasContactRequest()) { "expected ContactRequest, got ${detailReq.bodyCase}" }
                detailId = detailReq.contactRequest.id
                val fx = book.firstOrNull { it.id == detailId }
                    ?: error("unexpected ContactRequest id '$detailId' (fixtures out of lock-step)")
                assertEquals("c-1", detailId, "G3 must open the known fixed contact")
                val full = toProto(fx, withAvatar = true)
                detailPhones = full.phonesCount
                detailEmails = full.emailsCount
                detailOrg = full.org
                avatarBytes = full.avatarThumb.size()
                ch.send(
                    Envelope.newBuilder().setProtocolVersion(1)
                        .setContactDetail(ContactDetail.newBuilder().setContact(full)).build(),
                )
                log("G3: replied ContactDetail{id=$detailId, phones=$detailPhones, emails=$detailEmails, avatar=$avatarBytes B}")
            }
        }

        writeAtomic(
            File(dir, "jvm-contacts-result.txt"),
            ("list-ids=$listIds\n" +
                "list-next-cursor=$listCursor\n" +
                "search-query=$searchQuery\n" +
                "search-ids=$searchIds\n" +
                "detail-id=$detailId\n" +
                "detail-phones=$detailPhones\n" +
                "detail-emails=$detailEmails\n" +
                "detail-org=$detailOrg\n" +
                "avatar-bytes=$avatarBytes\n").toByteArray(),
        )
    }
}
