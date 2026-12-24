import Foundation

/// The app's private folder, `Application Support/Compote`, shared by every persistent store.
enum AppSupport {
    /// Nil when the folder is unavailable; each store then falls back as it documents.
    static let directory: URL? = {
        #if DEBUG
        if isTestHost {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("compote-tests-\(UUID().uuidString)", isDirectory: true)
        }
        #endif
        return (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                             appropriateFor: nil, create: true))?
            .appendingPathComponent("Compote", isDirectory: true)
    }()

    #if DEBUG
    /// The unit tests are hosted by the real app, so without this they would read and write the
    /// developer's own pairing, Keychain item and clipboard.
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    #endif
}
