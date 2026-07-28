package app.compote.transport

import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.bouncycastle.asn1.x500.X500Name
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.cert.X509Certificate
import java.time.Duration
import java.time.Instant
import java.util.Date
import java.util.UUID

/** A device's stable identity: a per-install id plus an EC keypair and a self-signed X.509 cert. */
class DeviceIdentity(
    val deviceId: String,
    val keyPair: KeyPair,
    val certificate: X509Certificate,
) {
    companion object {
        fun generate(
            deviceId: String = UUID.randomUUID().toString(),
            notBefore: Instant = Instant.now(),
            lifetime: Duration = Duration.ofDays(3650),
            serial: BigInteger = BigInteger.valueOf(System.currentTimeMillis()),
        ): DeviceIdentity {
            val kpg = KeyPairGenerator.getInstance("EC")
            kpg.initialize(java.security.spec.ECGenParameterSpec("secp256r1")) // explicit P-256
            val kp = kpg.generateKeyPair()
            val name = X500Name("CN=$deviceId")
            val builder = JcaX509v3CertificateBuilder(
                name, serial, Date.from(notBefore), Date.from(notBefore.plus(lifetime)), name, kp.public,
            )
            val signer = JcaContentSignerBuilder("SHA256withECDSA").build(kp.private)
            val cert = JcaX509CertificateConverter().getCertificate(builder.build(signer))
            return DeviceIdentity(deviceId, kp, cert)
        }
    }
}
