package app.compote.pairing

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import app.compote.transport.DeviceIdentity
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyPair
import java.security.KeyStore
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.spec.GCMParameterSpec

/**
 * Seals/opens a byte blob at rest. Abstracted so the identity-persistence logic is unit-testable on
 * the JVM (with a trivial box + temp dir), while production anchors the key material in the Android
 * Keystore ([KeystoreSecretBox]).
 */
interface SecretBox {
    fun seal(plaintext: ByteArray): ByteArray
    fun open(ciphertext: ByteArray): ByteArray
}

/**
 * AES-256-GCM sealing with a NON-EXPORTABLE key held in the Android Keystore (hardware-backed where
 * available). The key never leaves the TEE; the ciphertext (`iv || ct+tag`) is what we persist. This
 * is what makes the on-disk identity blob meaningfully "stored in the Android Keystore" per the plan.
 */
class KeystoreSecretBox(private val alias: String = "compote-identity-key") : SecretBox {
    private companion object {
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_LEN = 12
        const val TAG_BITS = 128
    }

    private fun key(): javax.crypto.SecretKey {
        val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (ks.getEntry(alias, null) as? KeyStore.SecretKeyEntry)?.let { return it.secretKey }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        gen.init(
            KeyGenParameterSpec.Builder(
                alias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return gen.generateKey()
    }

    override fun seal(plaintext: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION).apply { init(Cipher.ENCRYPT_MODE, key()) }
        val iv = cipher.iv
        val ct = cipher.doFinal(plaintext)
        return iv + ct
    }

    override fun open(ciphertext: ByteArray): ByteArray {
        require(ciphertext.size > IV_LEN) { "ciphertext too short" }
        val iv = ciphertext.copyOfRange(0, IV_LEN)
        val ct = ciphertext.copyOfRange(IV_LEN, ciphertext.size)
        val cipher = Cipher.getInstance(TRANSFORMATION).apply {
            init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(TAG_BITS, iv))
        }
        return cipher.doFinal(ct)
    }
}

/**
 * Persists the app's [DeviceIdentity] so the phone's cert DER (and `deviceId`) are STABLE across
 * launches — otherwise every reconnect would look like an identity change to the paired Mac. The EC
 * private key + self-signed cert are serialized to a PKCS#12 blob, [SecretBox]-sealed, and written to
 * `dir/identity.p12.enc`; the (non-secret) `deviceId` lives beside it in `dir/device-id`. On launch
 * the blob is opened, the PKCS#12 parsed, and the SAME identity reconstructed. Generated exactly once.
 *
 * A corrupt/undecryptable blob is treated as first-run (regenerate) rather than crashing startup; the
 * only cost is a fresh identity (the user re-pairs), never a boot loop.
 */
class IdentityStore(
    private val dir: File,
    private val box: SecretBox,
) {
    @Volatile private var cached: DeviceIdentity? = null

    @Synchronized
    fun load(): DeviceIdentity {
        cached?.let { return it }
        dir.mkdirs()
        val blob = File(dir, BLOB)
        val idFile = File(dir, ID_FILE)
        if (blob.exists() && idFile.exists()) {
            val loaded = runCatching { deserialize(box.open(blob.readBytes()), idFile.readText().trim()) }
                .getOrNull()
            if (loaded != null) {
                cached = loaded
                return loaded
            }
        }
        // First run (or unrecoverable blob): generate ONCE and persist.
        val deviceId = UUID.randomUUID().toString()
        val identity = DeviceIdentity.generate(
            deviceId = deviceId,
            serial = java.math.BigInteger(64, SecureRandom()).abs(),
        )
        writeAtomic(blob, box.seal(serialize(identity)))
        writeAtomic(idFile, deviceId.toByteArray())
        cached = identity
        return identity
    }

    private fun serialize(identity: DeviceIdentity): ByteArray {
        val ks = KeyStore.getInstance("PKCS12").apply { load(null, null) }
        ks.setKeyEntry(ALIAS, identity.keyPair.private, P12_PW, arrayOf(identity.certificate))
        val bos = ByteArrayOutputStream()
        ks.store(bos, P12_PW)
        return bos.toByteArray()
    }

    private fun deserialize(bytes: ByteArray, deviceId: String): DeviceIdentity {
        val ks = KeyStore.getInstance("PKCS12").apply { load(bytes.inputStream(), P12_PW) }
        val key = ks.getKey(ALIAS, P12_PW) as PrivateKey
        val cert = ks.getCertificate(ALIAS) as X509Certificate
        return DeviceIdentity(deviceId, KeyPair(cert.publicKey, key), cert)
    }

    private fun writeAtomic(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        tmp.writeBytes(bytes)
        check(tmp.renameTo(target)) { "atomic rename failed for ${target.absolutePath}" }
    }

    companion object {
        private const val BLOB = "identity.p12.enc"
        private const val ID_FILE = "device-id"
        private const val ALIAS = "self"
        private val P12_PW = CharArray(0)

        /** Production factory: filesDir-backed, sealed by an Android-Keystore AES key. */
        fun forApp(context: Context): IdentityStore =
            IdentityStore(File(context.filesDir, "identity"), KeystoreSecretBox())
    }
}
