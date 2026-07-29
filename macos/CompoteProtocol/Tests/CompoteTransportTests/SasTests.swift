import XCTest
@testable import CompoteTransport

final class SasTests: XCTestCase {
    private func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }
    private func toHex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    private let nonceAA = Data(repeating: 0xAA, count: 32)
    private let nonceBB = Data(repeating: 0xBB, count: 32)

    func testCommitKnownAnswer() {
        XCTAssertEqual(
            "e0e77a507412b120f6ede61f62295b1a7b2ff19d3dcc8f7253e51663470c888e",
            toHex(Sas.commit(nonceAA))
        )
    }

    func testCommitIsSha256Length() {
        XCTAssertEqual(32, Sas.commit(nonceBB).count)
    }

    func testDeriveKnownAnswerVector() throws {
        let sas = try Sas.derive(certI: hex("01020304"), nonceI: nonceAA, certR: hex("01020305"), nonceR: nonceBB)
        XCTAssertEqual("822 646", sas)
    }

    func testDeriveIsCanonicalOrderIndependent() throws {
        let forward = try Sas.derive(certI: hex("01020304"), nonceI: nonceAA, certR: hex("01020305"), nonceR: nonceBB)
        let reversed = try Sas.derive(certI: hex("01020305"), nonceI: nonceBB, certR: hex("01020304"), nonceR: nonceAA)
        XCTAssertEqual(forward, reversed)
        XCTAssertEqual("822 646", reversed)
    }

    func testDeriveDiffersForDifferentPeerCert() throws {
        let honest = try Sas.derive(certI: hex("01020304"), nonceI: nonceAA, certR: hex("01020305"), nonceR: nonceBB)
        let mitm = try Sas.derive(certI: hex("01020304"), nonceI: nonceAA, certR: hex("01020306"), nonceR: nonceBB)
        XCTAssertNotEqual(honest, mitm)
    }

    func testDeriveRejectsIdenticalCerts() {
        XCTAssertThrowsError(try Sas.derive(certI: hex("01020304"), nonceI: nonceAA, certR: hex("01020304"), nonceR: nonceBB)) {
            XCTAssertEqual($0 as? SasError, .identicalCerts)
        }
    }

    func testDeriveRejectsWrongNonceLength() {
        XCTAssertThrowsError(try Sas.derive(certI: hex("01020304"), nonceI: Data(count: 31), certR: hex("01020305"), nonceR: nonceBB))
        XCTAssertThrowsError(try Sas.derive(certI: hex("01020304"), nonceI: nonceAA, certR: hex("01020305"), nonceR: Data(count: 33)))
    }

    func testCodeIsAlwaysSixDigitsGrouped() throws {
        let sas = try Sas.derive(certI: hex("00"), nonceI: nonceAA, certR: hex("01"), nonceR: nonceBB)
        XCTAssertNotNil(sas.range(of: #"^\d{3} \d{3}$"#, options: .regularExpression))
    }
}
