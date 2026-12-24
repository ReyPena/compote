import Foundation
import Crypto
import X509
import SwiftASN1

/// A device's stable identity: a per-install id plus a P-256 keypair and a self-signed X.509 cert.
public struct DeviceIdentity: Sendable {
    public let deviceID: String
    public let privateKey: P256.Signing.PrivateKey
    public let certificate: Certificate

    public var certificateDER: [UInt8] {
        var serializer = DER.Serializer()
        // Certificate is DER-serializable; force-try is safe for a well-formed cert we just built.
        try! serializer.serialize(certificate)
        return serializer.serializedBytes
    }

    public static func generate(
        deviceID: String = UUID().uuidString,
        notValidBefore: Date = Date(),
        lifetime: TimeInterval = 3650 * 24 * 3600
    ) throws -> DeviceIdentity {
        let key = P256.Signing.PrivateKey()
        let certKey = Certificate.PrivateKey(key)
        let name = try DistinguishedName { CommonName(deviceID) }
        let cert = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: certKey.publicKey,
            notValidBefore: notValidBefore,
            notValidAfter: notValidBefore.addingTimeInterval(lifetime),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
            },
            issuerPrivateKey: certKey
        )
        return DeviceIdentity(deviceID: deviceID, privateKey: key, certificate: cert)
    }

    // MARK: - Persistence

    /// The P-256 private key's 32-byte raw scalar, for secure persistence (Keychain / container).
    public var privateKeyRaw: Data {
        privateKey.rawRepresentation
    }

    /// Reconstructs a `DeviceIdentity` from persisted material (`privateKeyRaw` + `certificateDER`
    /// + the stable `deviceID`), yielding a byte-identical identity across launches. The private
    /// key is rebuilt from its raw scalar and the certificate is parsed from its exact stored DER
    /// (no regeneration — a fresh `generate()` would mint a new serial/validity and thus a new DER).
    public static func restore(deviceID: String, privateKeyRaw: Data, certificateDER: Data) throws -> DeviceIdentity {
        let key = try P256.Signing.PrivateKey(rawRepresentation: privateKeyRaw)
        let cert = try Certificate(derEncoded: [UInt8](certificateDER))
        return DeviceIdentity(deviceID: deviceID, privateKey: key, certificate: cert)
    }
}
