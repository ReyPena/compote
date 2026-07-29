import Foundation
import Observation

/// App-wide observable state. Task-1 scope holds only the connection indicator
/// state (a togglable stub) and the currently-paired peer name. Real wiring to
/// `CompoteTransport` lands in Task 4.
@MainActor
@Observable
final class AppModel {
    var connectionState: ConnectionState = .unpaired
    var pairedDeviceName: String? = nil

    /// App marketing version + build, read from the bundle Info.plist.
    /// Used by the About panel and the About row in Settings.
    var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    var versionDisplay: String { "Version \(shortVersion) (\(buildNumber))" }

    #if DEBUG
    /// Debug-only helper so the menu can cycle the indicator for screenshots /
    /// manual verification before real state wiring exists.
    func cycleDemoState() {
        let all = ConnectionState.allCases
        guard let idx = all.firstIndex(of: connectionState) else { return }
        connectionState = all[(idx + 1) % all.count]
        pairedDeviceName = (connectionState == .unpaired) ? nil : "Pixel 8"
    }
    #endif
}
