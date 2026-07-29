import XCTest
@testable import CompoteTransport

/// Asserts the Swift implementation reproduces the shared cross-language known-answer vectors in
/// `proto/fixtures/pairing-kat.json` — byte-for-byte agreement with the JVM stack (which asserts
/// the identical file). This is the key interop deliverable.
final class PairingKatFixturesTests: XCTestCase {
    private func hex(_ s: String) -> Data {
        var d = Data(); var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }
    private func toHex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    private lazy var fixture: [String: Any] = {
        var dir = URL(fileURLWithPath: #filePath)
        while dir.path != "/" {
            let candidate = dir.appendingPathComponent("proto/fixtures/pairing-kat.json")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let data = try! Data(contentsOf: candidate)
                return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            }
            dir = dir.deletingLastPathComponent()
        }
        fatalError("could not locate proto/fixtures/pairing-kat.json")
    }()

    func testSasVectorsMatch() throws {
        let sas = fixture["sas"] as! [String: Any]
        let vectors = sas["vectors"] as! [[String: Any]]
        XCTAssertGreaterThanOrEqual(vectors.count, 3)
        for v in vectors {
            let code = try Sas.derive(
                certI: hex(v["cert_i"] as! String),
                nonceI: hex(v["nonce_i"] as! String),
                certR: hex(v["cert_r"] as! String),
                nonceR: hex(v["nonce_r"] as! String)
            )
            XCTAssertEqual(v["code"] as! String, code, "SAS vector \(v["name"] ?? "?")")
        }
    }

    func testCommitVectorsMatch() {
        let commit = fixture["commit"] as! [String: Any]
        let vectors = commit["vectors"] as! [[String: Any]]
        XCTAssertGreaterThanOrEqual(vectors.count, 3)
        for v in vectors {
            XCTAssertEqual(
                v["commit"] as! String,
                toHex(Sas.commit(hex(v["nonce"] as! String))),
                "commit vector \(v["name"] ?? "?")"
            )
        }
    }

    func testQrFingerprintAndUriMatch() throws {
        let qr = fixture["qr"] as! [String: Any]
        let v = (qr["vectors"] as! [[String: Any]]).first!
        let der = hex(v["cert_der"] as! String)
        let fp = v["fingerprint"] as! String
        XCTAssertEqual(fp, QrToken.fingerprint(der))
        XCTAssertTrue(QrToken.verifyPresentedCert(der, fp))

        let uri = try QrToken.build(
            host: v["endpoint_host"] as! String,
            port: v["endpoint_port"] as! Int,
            deviceID: v["device_id"] as! String,
            certDER: der,
            token: hex(v["token"] as! String)
        )
        XCTAssertEqual(v["uri"] as! String, uri)
        XCTAssertEqual(v["token_b64url"] as! String, String(uri[uri.range(of: "tk=")!.upperBound...]))
    }
}
