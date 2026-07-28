import Foundation

/// A peer discovered on the local network, mirroring the JVM `DiscoveredPeer(deviceId, host, port)`.
public struct DiscoveredPeer: Equatable, Sendable {
    public let deviceID: String
    public let host: String
    public let port: UInt16

    public init(deviceID: String, host: String, port: UInt16) {
        self.deviceID = deviceID
        self.host = host
        self.port = port
    }
}

/// A cancellable handle, mirroring the JVM `java.lang.AutoCloseable` returned by `Discovery.browse`
/// (and by `UdpBeacon.advertise`). Calling `cancel()` more than once is a no-op.
public protocol AutoCloseableToken: Sendable {
    func cancel()
}

/// Transport-agnostic discovery. Production impls: mDNS/NsdManager (Android), Bonjour (macOS).
/// Mirrors the JVM `app.compote.transport.Discovery` contract exactly.
public protocol Discovery {
    func browse(onPeer: @escaping (DiscoveredPeer) -> Void) -> AutoCloseableToken
}

/// A generic closure-backed `AutoCloseableToken`. Thread-safe and idempotent: the underlying
/// `onCancel` closure runs at most once even under concurrent `cancel()` calls.
public final class DiscoveryHandle: AutoCloseableToken, @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (() -> Void)?

    public init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    public func cancel() {
        lock.lock()
        let action = onCancel
        onCancel = nil
        lock.unlock()
        action?()
    }
}
