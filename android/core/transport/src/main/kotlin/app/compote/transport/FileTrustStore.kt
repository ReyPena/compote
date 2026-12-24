package app.compote.transport

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate

/** File-backed TOFU store. Each pin is a DER cert file named by SHA-256(deviceId). */
class FileTrustStore(private val dir: File) : TrustStore {
    private val pins = java.util.concurrent.ConcurrentHashMap<String, X509Certificate>()
    private val ids = java.util.concurrent.ConcurrentHashMap<String, String>() // fileKey -> deviceId (in-memory index)

    init {
        dir.mkdirs()
        val cf = CertificateFactory.getInstance("X.509")
        // index file maps fileKey -> deviceId so we can reload without leaking device_ids into names
        val index = File(dir, "index.tsv")
        if (index.exists()) {
            index.readLines().forEach { line ->
                val tab = line.indexOf('\t'); if (tab <= 0) return@forEach
                val fileKey = line.substring(0, tab); val deviceId = line.substring(tab + 1)
                val certFile = File(dir, "$fileKey.der")
                if (certFile.exists()) {
                    runCatching {
                        val cert = certFile.inputStream().use { cf.generateCertificate(it) as X509Certificate }
                        pins[deviceId] = cert; ids[fileKey] = deviceId
                    } // a single corrupt .der must not crash construction / app startup
                }
            }
        }
    }

    private fun fileKey(deviceId: String): String {
        val h = MessageDigest.getInstance("SHA-256").digest(deviceId.toByteArray())
        return h.joinToString("") { "%02x".format(it) }
    }

    private fun rewriteIndex() {
        val text = ids.entries.joinToString("\n") { "${it.key}\t${it.value}" }
        writeAtomically(File(dir, "index.tsv"), text.toByteArray())
    }

    /**
     * Write [bytes] to a sibling temp then atomically rename it over [target] (see [pin]). Throws if
     * [target] could not be replaced, so a pin that is not on disk is never reported as saved.
     */
    private fun writeAtomically(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, "${target.name}.tmp")
        FileOutputStream(tmp).use { it.write(bytes); it.fd.sync() } // on disk before it becomes the target
        runCatching {
            Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
        }.onFailure {
            // ATOMIC_MOVE can be unsupported on exotic filesystems — fall back to a best-effort
            // replacing move, still never a partial in-place write of the target.
            try {
                Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
            } catch (e: IOException) {
                tmp.delete()
                throw e
            }
        }
    }

    @Synchronized
    override fun pin(deviceId: String, cert: X509Certificate) {
        // deviceId is peer-influenced; a tab/newline would corrupt the index.tsv TSV format and
        // could silently drop or downgrade a pin on reload.
        require(deviceId.none { it == '\t' || it == '\n' || it == '\r' }) {
            "deviceId must not contain control characters"
        }
        val key = fileKey(deviceId)
        // P2-11: write the DER to a temp file then atomically rename it over the pin, so a crash
        // mid-write can never leave a half-written `.der` (which reload would skip as corrupt →
        // forced re-pair). The rename is atomic within the same directory on POSIX/Android.
        writeAtomically(File(dir, "$key.der"), cert.encoded)
        ids[key] = deviceId
        try {
            rewriteIndex()
        } catch (e: IOException) {
            ids.remove(key)
            throw e
        }
        pins[deviceId] = cert // trusted only once it is saved
    }

    override fun pinned(deviceId: String): X509Certificate? = pins[deviceId]

    override fun evaluate(deviceId: String, presented: X509Certificate): Trust {
        val known = pins[deviceId] ?: return Trust.UNKNOWN
        return if (known.encoded.contentEquals(presented.encoded)) Trust.TRUSTED else Trust.CHANGED
    }

    @Synchronized
    override fun unpin(deviceId: String) {
        val key = fileKey(deviceId)
        File(dir, "$key.der").delete()
        pins.remove(deviceId); ids.remove(key)
        rewriteIndex()
    }
}
