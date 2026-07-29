import XCTest
@testable import CompoteTransport

final class QrTokenTests: XCTestCase {
    private let certDER = Data([0x30, 0x82, 0xbe, 0xef, 0x01, 0x02]) // "3082beef0102"
    private let token = Data((0..<16).map { UInt8($0) })

    func testFingerprintIsLowercaseHexSha256() {
        let fp = QrToken.fingerprint(certDER)
        XCTAssertEqual(64, fp.count)
        XCTAssertNotNil(fp.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression))
    }

    func testTokenEncodesAsBase64UrlNoPad22Chars() throws {
        let uri = try QrToken.build(host: "192.168.1.5", port: 5220, deviceID: "dev-abc", certDER: certDER, token: token)
        let parsed = try QrToken.parse(uri)
        XCTAssertEqual(token, parsed.token)
        let tk = String(uri[uri.range(of: "tk=")!.upperBound...])
        XCTAssertEqual(22, tk.count)
        XCTAssertFalse(tk.contains("="))
    }

    func testRoundTripIpv4() throws {
        let uri = try QrToken.build(host: "192.168.1.5", port: 5220, deviceID: "dev-abc", certDER: certDER, token: token)
        let parsed = try QrToken.parse(uri)
        XCTAssertEqual(1, parsed.version)
        XCTAssertEqual("192.168.1.5", parsed.host)
        XCTAssertEqual(5220, parsed.port)
        XCTAssertEqual("dev-abc", parsed.deviceID)
        XCTAssertEqual(QrToken.fingerprint(certDER), parsed.fingerprint)
        XCTAssertEqual(token, parsed.token)
    }

    func testRoundTripIpv6IsBracketed() throws {
        let uri = try QrToken.build(host: "::1", port: 5220, deviceID: "dev-abc", certDER: certDER, token: token)
        XCTAssertTrue(uri.contains("%5B") || uri.contains("["))
        let parsed = try QrToken.parse(uri)
        XCTAssertEqual("::1", parsed.host)
        XCTAssertEqual(5220, parsed.port)
    }

    func testRoundTripPercentEncodesDeviceId() throws {
        let uri = try QrToken.build(host: "h", port: 1, deviceID: "a b/c?d", certDER: certDER, token: token)
        let parsed = try QrToken.parse(uri)
        XCTAssertEqual("a b/c?d", parsed.deviceID)
    }

    func testVerifyPresentedCertMatches() {
        let fp = QrToken.fingerprint(certDER)
        XCTAssertTrue(QrToken.verifyPresentedCert(certDER, fp))
    }

    func testVerifyPresentedCertRejectsMismatch() {
        let fp = QrToken.fingerprint(certDER)
        XCTAssertFalse(QrToken.verifyPresentedCert(Data([0xde, 0xad, 0xbe, 0xef]), fp))
    }

    func testParseRejectsWrongScheme() {
        XCTAssertThrowsError(try QrToken.parse("https://pair?v=1&ep=h:1&id=x&fp=00&tk=AA"))
    }

    func testBuildRejectsWrongTokenLength() {
        XCTAssertThrowsError(try QrToken.build(host: "h", port: 1, deviceID: "x", certDER: certDER, token: Data(count: 15)))
    }
}
