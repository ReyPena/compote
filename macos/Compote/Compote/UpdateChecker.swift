import Foundation
import Observation
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Configuration

/// Where the in-app "Check for Updates" flow looks for a newer build.
///
/// Compote's beta ships via **GitHub Releases** (no App Store, no Sparkle appcast,
/// zero heavy dependencies). The check hits the public GitHub REST API's
/// `releases/latest` endpoint, reads the release's `tag_name`, and compares it to the
/// running bundle version. Everything is `URLSession` + in-memory: no telemetry, no
/// persisted state, no third-party SDK.
///
/// To point the check at the real distribution repo, set `repositorySlug` to the
/// `owner/repo` slug — that is the ONLY value that needs changing.
enum UpdateConfig {
    /// GitHub `owner/repo` slug the update check queries.
    ///
    /// TODO(release): PLACEHOLDER — replace `compote-app/compote` with the real GitHub
    /// distribution slug BEFORE cutting the first beta release (see docs/RELEASE.md
    /// "Updater"). Until this points at the actual releases repo, "Check for Updates"
    /// will resolve against a non-existent/other repo. Kept as a single easy-to-edit
    /// constant on purpose so this is the ONLY line that changes.
    static let repositorySlug = "compote-app/compote"

    /// `releases/latest` REST endpoint. GitHub returns the most recent **non-draft,
    /// non-prerelease** release; a beta that publishes pre-releases should instead list
    /// `.../releases` and take element 0 — noted here so the expectation is explicit.
    static var latestReleaseAPIEndpoint: URL {
        URL(string: "https://api.github.com/repos/\(repositorySlug)/releases/latest")!
    }

    /// Human-facing releases page, used as a safe fallback when the API response has no
    /// usable `html_url` (offline-friendly: this is a plain constant, never fetched).
    static var releasesPageURL: URL {
        URL(string: "https://github.com/\(repositorySlug)/releases/latest")!
    }
}

// MARK: - Semantic version (pure, testable)

/// A `major.minor.patch` semantic version parsed from a release tag.
///
/// Deliberately liberal on input and strict on output: a leading `v`/`V` is dropped,
/// missing minor/patch components default to `0` (so `"1"` == `1.0.0`), and any
/// pre-release / build-metadata suffix (`-beta.2`, `+sha`) is ignored for the beta
/// channel's newer/older decision. Anything that does not begin with a numeric
/// component fails to parse (`parse` returns `nil`) so callers can report a clean
/// "couldn't read the latest version" rather than silently comparing garbage.
struct SemanticVersion: Comparable, CustomStringConvertible, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    init(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parse a tag such as `"v1.2.3"`, `"1.2"`, or `"0.1.0-beta.1"`. Returns `nil` for
    /// malformed input (empty, non-numeric, negative). PURE — no I/O, safe to unit test.
    static func parse(_ raw: String) -> SemanticVersion? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let first = s.first, first == "v" || first == "V" {
            s.removeFirst()
        }
        // Strip pre-release / build metadata: keep only the leading dotted-number core.
        if let cut = s.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            s = String(s[..<cut])
        }
        guard !s.isEmpty else { return nil }

        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 1, parts.count <= 3 else { return nil }

        var components = [0, 0, 0]
        for (i, part) in parts.enumerated() {
            guard let value = Int(part), value >= 0 else { return nil }
            components[i] = value
        }
        return SemanticVersion(components[0], components[1], components[2])
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    var description: String { "\(major).\(minor).\(patch)" }
}

// MARK: - Release fetching (injectable)

/// The minimal release shape the check needs. Decoded from GitHub's JSON but kept as a
/// plain value so tests can construct one without touching the network.
struct ReleaseInfo: Sendable, Equatable {
    /// Release tag, e.g. `"v0.2.0"`.
    let tagName: String
    /// Human-facing release page to open when an update is available.
    let webURL: URL
}

/// Abstracts the "get the latest release" step so tests inject a fake and NEVER hit the
/// network. The production conformer is `GitHubReleaseFetcher`.
protocol ReleaseFetching: Sendable {
    func fetchLatestRelease() async throws -> ReleaseInfo
}

/// Fetches the latest release from GitHub's public REST API via `URLSession`.
/// No auth (public repo), no caching, no telemetry — a single GET decoded in memory.
struct GitHubReleaseFetcher: ReleaseFetching {
    let endpoint: URL
    let fallbackWebURL: URL
    var session: URLSession = .shared

    init(endpoint: URL = UpdateConfig.latestReleaseAPIEndpoint,
         fallbackWebURL: URL = UpdateConfig.releasesPageURL,
         session: URLSession = .shared) {
        self.endpoint = endpoint
        self.fallbackWebURL = fallbackWebURL
        self.session = session
    }

    private struct Payload: Decodable {
        let tag_name: String
        let html_url: String?
    }

    func fetchLatestRelease() async throws -> ReleaseInfo {
        var request = URLRequest(url: endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Compote-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdateError.badStatus(http.statusCode)
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        return ReleaseInfo(tagName: payload.tag_name,
                           webURL: Self.trustedPage(payload.html_url) ?? fallbackWebURL)
    }

    /// The page is handed to the system to open, so only a GitHub web page is accepted: any other
    /// scheme in the response could launch another app.
    static func trustedPage(_ raw: String?) -> URL? {
        guard let url = raw.flatMap(URL.init(string:)), url.scheme == "https", url.host() == "github.com",
              url.user() == nil else { return nil }
        return url
    }
}

/// Errors surfaced by the update check. `LocalizedError` so the UI shows a friendly line.
enum UpdateError: LocalizedError, Equatable {
    case badStatus(Int)
    case unreadableLatestVersion(String)
    case unknownCurrentVersion

    var errorDescription: String? {
        switch self {
        case .badStatus(let code):
            return "The update server returned an unexpected response (\(code))."
        case .unreadableLatestVersion(let tag):
            return "Couldn't read the latest version (\"\(tag)\")."
        case .unknownCurrentVersion:
            return "Couldn't determine the installed version."
        }
    }
}

// MARK: - Checker (observable, MainActor)

/// Drives the Settings/About "Check for Updates…" button with honest states.
///
/// Flow: `check()` asks the injected `ReleaseFetching` for the latest release, parses its
/// tag, and compares (pure `SemanticVersion`) against the running bundle version. Result
/// is one of up-to-date / update-available / failed — nothing is downloaded or persisted;
/// `openLatest()` just opens the release page in the browser.
@MainActor
@Observable
final class UpdateChecker {
    /// The states the button reflects. `Equatable` so views diff cheaply.
    enum State: Equatable {
        case idle
        case checking
        case upToDate(current: String)
        case updateAvailable(latest: String, url: URL)
        case failed(String)
    }

    private(set) var state: State = .idle

    private let fetcher: ReleaseFetching
    private let currentVersion: SemanticVersion?

    /// - Parameters:
    ///   - fetcher: release source (defaults to GitHub; tests inject a fake).
    ///   - currentVersionString: running version; defaults to `CFBundleShortVersionString`.
    init(fetcher: ReleaseFetching = GitHubReleaseFetcher(),
         currentVersionString: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) {
        self.fetcher = fetcher
        self.currentVersion = currentVersionString.flatMap(SemanticVersion.parse)
    }

    /// Pure decision: given `current` and a fetched `latest` tag, what should the UI say?
    /// Extracted so it is trivially unit-testable and shared by `check()`. No I/O.
    static func decide(current: SemanticVersion?, release: ReleaseInfo) -> State {
        guard let current else { return .failed(UpdateError.unknownCurrentVersion.errorDescription!) }
        guard let latest = SemanticVersion.parse(release.tagName) else {
            return .failed(UpdateError.unreadableLatestVersion(release.tagName).errorDescription!)
        }
        if latest > current {
            return .updateAvailable(latest: latest.description, url: release.webURL)
        }
        return .upToDate(current: current.description)
    }

    /// Runs the check. Sets `.checking`, then resolves to a terminal state. Offline / DNS /
    /// timeout failures land in `.failed` with a friendly message (never throws to the UI).
    func check() async {
        state = .checking
        do {
            let release = try await fetcher.fetchLatestRelease()
            state = UpdateChecker.decide(current: currentVersion, release: release)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription
                ?? "Couldn't reach the update server. Check your connection and try again."
            state = .failed(message)
        }
    }

    /// Opens the release page for the pending update (no-op unless an update is available).
    func openLatest() {
        guard case .updateAvailable(_, let url) = state else { return }
        #if canImport(AppKit)
        NSWorkspace.shared.open(url)
        #endif
    }
}
