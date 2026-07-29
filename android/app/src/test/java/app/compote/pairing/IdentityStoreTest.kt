package app.compote.pairing

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * Persistent-identity proof (plan task §4): the app's identity must be generated ONCE and reused, so
 * the phone's cert DER + `deviceId` are STABLE across launches — otherwise every reconnect would look
 * like an identity change to the paired Mac. Uses a passthrough [SecretBox] + a temp dir so the pure
 * persistence logic is exercised on the JVM (production seals the same blob with an Android-Keystore
 * AES key via [KeystoreSecretBox]).
 */
class IdentityStoreTest {
    @get:Rule val tmp = TemporaryFolder()

    /** A trivial box standing in for the Keystore-sealed one under JVM unit test. */
    private class PassthroughBox : SecretBox {
        override fun seal(plaintext: ByteArray) = plaintext.copyOf()
        override fun open(ciphertext: ByteArray) = ciphertext.copyOf()
    }

    @Test
    fun loadedCertDerAndDeviceIdAreStableAcrossTwoLoads() {
        val dir = tmp.newFolder("identity")
        val box = PassthroughBox()

        // First launch: generates + persists.
        val first = IdentityStore(dir, box).load()
        // Second launch: a fresh store instance reads the persisted blob back.
        val second = IdentityStore(dir, box).load()

        assertEquals("deviceId must be stable across launches", first.deviceId, second.deviceId)
        assertArrayEquals(
            "cert DER must be byte-identical across launches (stable identity)",
            first.certificate.encoded, second.certificate.encoded,
        )
        // And the private key must still match the cert (usable for TLS after reload).
        assertArrayEquals(
            "public key must match across launches",
            first.keyPair.public.encoded, second.keyPair.public.encoded,
        )
    }

    @Test
    fun sameInstanceCachesAndDoesNotRegenerate() {
        val dir = tmp.newFolder("identity")
        val store = IdentityStore(dir, PassthroughBox())
        val a = store.load()
        val b = store.load()
        assertTrue("repeated load() on one instance returns the cached identity", a === b)
    }

    @Test
    fun corruptBlobIsTreatedAsFirstRunNotACrash() {
        val dir = tmp.newFolder("identity")
        val box = PassthroughBox()
        IdentityStore(dir, box).load() // create real blob

        // Corrupt the persisted PKCS#12 blob; a fresh store must regenerate rather than throw.
        java.io.File(dir, "identity.p12.enc").writeBytes(byteArrayOf(1, 2, 3, 4))
        val recovered = IdentityStore(dir, box).load()
        assertTrue("regenerated identity has a non-empty cert", recovered.certificate.encoded.isNotEmpty())
    }
}
