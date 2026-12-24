import XCTest
@testable import Compote

/// Ports `UpdaterSelfTest`: `SemanticVersion` parse/compare (liberal-in/strict-out), the pure
/// `decide(...)`, and the async `check()` over an injected fake fetcher (available / up-to-date /
/// offline-failed) — never touching the network.
@MainActor
final class UpdateCheckerTests: XCTestCase {

    private struct FakeFetcher: ReleaseFetching {
        let result: Result<ReleaseInfo, Error>
        func fetchLatestRelease() async throws -> ReleaseInfo { try result.get() }
    }

    private func release(_ tag: String) -> ReleaseInfo {
        ReleaseInfo(tagName: tag, webURL: URL(string: "https://example.com/r")!)
    }

    // MARK: - Parsing

    func testSemanticVersionParsing() {
        XCTAssertEqual(SemanticVersion.parse("1.2.3"), SemanticVersion(1, 2, 3))
        XCTAssertEqual(SemanticVersion.parse("v0.1.0"), SemanticVersion(0, 1, 0))
        XCTAssertEqual(SemanticVersion.parse("V2.0.0"), SemanticVersion(2, 0, 0))
        XCTAssertEqual(SemanticVersion.parse("1.4"), SemanticVersion(1, 4, 0))
        XCTAssertEqual(SemanticVersion.parse("3"), SemanticVersion(3, 0, 0))
        XCTAssertEqual(SemanticVersion.parse("0.1.0-beta.2"), SemanticVersion(0, 1, 0))
        XCTAssertEqual(SemanticVersion.parse("1.2.3+abc123"), SemanticVersion(1, 2, 3))
        XCTAssertEqual(SemanticVersion.parse("  v1.0.0  "), SemanticVersion(1, 0, 0))

        XCTAssertNil(SemanticVersion.parse(""))
        XCTAssertNil(SemanticVersion.parse("banana"))
        XCTAssertNil(SemanticVersion.parse("1.x.0"))
        XCTAssertNil(SemanticVersion.parse("1.-2.0"))
        XCTAssertNil(SemanticVersion.parse("1.2.3.4"))
    }

    func testSemanticVersionCompareAndDescription() {
        XCTAssertTrue(SemanticVersion(0, 1, 1) > SemanticVersion(0, 1, 0))
        XCTAssertTrue(SemanticVersion(0, 2, 0) > SemanticVersion(0, 1, 9))
        XCTAssertTrue(SemanticVersion(1, 0, 0) > SemanticVersion(0, 9, 9))
        XCTAssertTrue(SemanticVersion(0, 1, 0) < SemanticVersion(0, 1, 1))
        XCTAssertEqual(SemanticVersion(1, 2, 3), SemanticVersion(1, 2, 3))
        XCTAssertFalse(SemanticVersion(1, 2, 3) > SemanticVersion(1, 2, 3))
        XCTAssertEqual(SemanticVersion(1, 2, 3).description, "1.2.3")
    }

    // MARK: - decide()

    func testDecide() {
        let current = SemanticVersion(0, 1, 0)
        if case .updateAvailable(let latest, _) = UpdateChecker.decide(current: current, release: release("v0.2.0")) {
            XCTAssertEqual(latest, "0.2.0")
        } else { XCTFail("expected updateAvailable") }

        XCTAssertEqual(UpdateChecker.decide(current: current, release: release("0.1.0")), .upToDate(current: "0.1.0"))
        XCTAssertEqual(UpdateChecker.decide(current: current, release: release("0.0.9")), .upToDate(current: "0.1.0"))

        if case .failed = UpdateChecker.decide(current: current, release: release("not-a-version")) {} else {
            XCTFail("malformed tag ⇒ failed")
        }
        if case .failed = UpdateChecker.decide(current: nil, release: release("1.0.0")) {} else {
            XCTFail("unknown current version ⇒ failed")
        }
    }

    // MARK: - check() over injected fetcher

    func testCheckUpdateAvailable() async {
        let up = UpdateChecker(fetcher: FakeFetcher(result: .success(release("v9.9.9"))), currentVersionString: "0.1.0")
        await up.check()
        if case .updateAvailable(let latest, _) = up.state { XCTAssertEqual(latest, "9.9.9") }
        else { XCTFail("expected updateAvailable, got \(up.state)") }
    }

    func testCheckUpToDate() async {
        let cur = UpdateChecker(fetcher: FakeFetcher(result: .success(release("0.1.0"))), currentVersionString: "0.1.0")
        await cur.check()
        XCTAssertEqual(cur.state, .upToDate(current: "0.1.0"))
    }

    func testCheckOfflineFailsGracefully() async {
        let off = UpdateChecker(fetcher: FakeFetcher(result: .failure(URLError(.notConnectedToInternet))),
                                currentVersionString: "0.1.0")
        await off.check()
        if case .failed = off.state {} else { XCTFail("offline ⇒ failed, got \(off.state)") }
    }

    func testUpdateErrorDescriptions() {
        XCTAssertNotNil(UpdateError.badStatus(500).errorDescription)
        XCTAssertNotNil(UpdateError.unreadableLatestVersion("x").errorDescription)
        XCTAssertNotNil(UpdateError.unknownCurrentVersion.errorDescription)
    }

    func testOnlyAGitHubWebPageIsOpened() {
        XCTAssertNotNil(GitHubReleaseFetcher.trustedPage("https://github.com/o/r/releases/tag/v1"))
        for bad in [nil, "", "file:///etc/passwd", "x-app://run", "http://github.com/o/r",
                    "https://github.com.example.com/o", "https://github.com@example.com/o"] {
            XCTAssertNil(GitHubReleaseFetcher.trustedPage(bad), bad ?? "nil")
        }
    }
}
