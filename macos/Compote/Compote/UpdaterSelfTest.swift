#if DEBUG
import Foundation
import AppKit

/// Argument-gated (`--updater-selftest`) verification of the update checker's PURE logic:
/// semantic-version parsing/compare (newer / older / equal, `v`-prefix, missing components,
/// pre-release suffix, malformed), plus the `decide(...)` decision and the async `check()`
/// path driven by an INJECTED fake fetcher — so nothing hits the network. Logs PASS/FAIL per
/// case (mirrors `ClipboardSelfTest`). Compiled out of Release; never runs on a normal launch.
enum UpdaterSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--updater-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        parseCases()
        compareCases()
        decideCases()
        await checkFlow()
        NSLog("COMPOTE_UPDATER_SELFTEST=DONE")
    }

    // MARK: - A) Parsing (liberal in, strict out)

    private static func parseCases() {
        check("parse.plain", SemanticVersion.parse("1.2.3") == SemanticVersion(1, 2, 3))
        check("parse.v-prefix", SemanticVersion.parse("v0.1.0") == SemanticVersion(0, 1, 0))
        check("parse.capital-v", SemanticVersion.parse("V2.0.0") == SemanticVersion(2, 0, 0))
        check("parse.missing-patch", SemanticVersion.parse("1.4") == SemanticVersion(1, 4, 0))
        check("parse.major-only", SemanticVersion.parse("3") == SemanticVersion(3, 0, 0))
        check("parse.prerelease-suffix", SemanticVersion.parse("0.1.0-beta.2") == SemanticVersion(0, 1, 0))
        check("parse.build-metadata", SemanticVersion.parse("1.2.3+abc123") == SemanticVersion(1, 2, 3))
        check("parse.whitespace", SemanticVersion.parse("  v1.0.0  ") == SemanticVersion(1, 0, 0))

        // Malformed → nil (so the UI can say "couldn't read the latest version").
        check("parse.empty-nil", SemanticVersion.parse("") == nil)
        check("parse.garbage-nil", SemanticVersion.parse("banana") == nil)
        check("parse.nonnumeric-nil", SemanticVersion.parse("1.x.0") == nil)
        check("parse.negative-nil", SemanticVersion.parse("1.-2.0") == nil)
        check("parse.too-many-nil", SemanticVersion.parse("1.2.3.4") == nil)
    }

    // MARK: - B) Compare (newer / older / equal)

    private static func compareCases() {
        check("cmp.patch-newer", SemanticVersion(0, 1, 1) > SemanticVersion(0, 1, 0))
        check("cmp.minor-newer", SemanticVersion(0, 2, 0) > SemanticVersion(0, 1, 9))
        check("cmp.major-newer", SemanticVersion(1, 0, 0) > SemanticVersion(0, 9, 9))
        check("cmp.older", SemanticVersion(0, 1, 0) < SemanticVersion(0, 1, 1))
        check("cmp.equal", SemanticVersion(1, 2, 3) == SemanticVersion(1, 2, 3))
        check("cmp.equal-not-greater", !(SemanticVersion(1, 2, 3) > SemanticVersion(1, 2, 3)))
    }

    // MARK: - C) decide(...) — pure decision the button reflects

    @MainActor private static func decideCases() {
        let current = SemanticVersion(0, 1, 0)

        let newer = UpdateChecker.decide(
            current: current,
            release: ReleaseInfo(tagName: "v0.2.0", webURL: URL(string: "https://example.com/r")!))
        check("decide.update-available", isUpdateAvailable(newer, latest: "0.2.0"))

        let same = UpdateChecker.decide(
            current: current,
            release: ReleaseInfo(tagName: "0.1.0", webURL: URL(string: "https://example.com/r")!))
        check("decide.up-to-date", same == .upToDate(current: "0.1.0"))

        let older = UpdateChecker.decide(
            current: current,
            release: ReleaseInfo(tagName: "0.0.9", webURL: URL(string: "https://example.com/r")!))
        check("decide.older-is-up-to-date", older == .upToDate(current: "0.1.0"))

        let malformed = UpdateChecker.decide(
            current: current,
            release: ReleaseInfo(tagName: "not-a-version", webURL: URL(string: "https://example.com/r")!))
        check("decide.malformed-failed", isFailed(malformed))
    }

    // MARK: - D) check() over the real async path with an INJECTED fake fetcher (no network)

    @MainActor private static func checkFlow() async {
        // Update available.
        let up = UpdateChecker(
            fetcher: FakeFetcher(result: .success(ReleaseInfo(tagName: "v9.9.9",
                                                              webURL: URL(string: "https://example.com/dl")!))),
            currentVersionString: "0.1.0")
        await up.check()
        check("flow.available", isUpdateAvailable(up.state, latest: "9.9.9"))

        // Up to date.
        let cur = UpdateChecker(
            fetcher: FakeFetcher(result: .success(ReleaseInfo(tagName: "0.1.0",
                                                              webURL: URL(string: "https://example.com/dl")!))),
            currentVersionString: "0.1.0")
        await cur.check()
        check("flow.up-to-date", cur.state == .upToDate(current: "0.1.0"))

        // Network failure → graceful .failed (offline path).
        let off = UpdateChecker(
            fetcher: FakeFetcher(result: .failure(URLError(.notConnectedToInternet))),
            currentVersionString: "0.1.0")
        await off.check()
        check("flow.offline-failed", isFailed(off.state))
    }

    // MARK: - helpers

    private static func isUpdateAvailable(_ s: UpdateChecker.State, latest: String) -> Bool {
        if case .updateAvailable(let v, _) = s { return v == latest }
        return false
    }

    private static func isFailed(_ s: UpdateChecker.State) -> Bool {
        if case .failed = s { return true }
        return false
    }

    private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_UPDATER_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }
}

/// Deterministic in-memory `ReleaseFetching` — returns a canned result, never touches
/// the network. Proves `check()` handles both success and failure paths.
private struct FakeFetcher: ReleaseFetching {
    let result: Result<ReleaseInfo, Error>
    func fetchLatestRelease() async throws -> ReleaseInfo { try result.get() }
}
#endif
