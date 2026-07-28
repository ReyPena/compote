import Foundation

public enum Trust: Equatable, Sendable {
    case trusted
    case unknown
    case changed
}

public enum TrustStoreError: Error, Equatable, Sendable {
    case invalidDeviceID
}

/// Trust-on-first-use pinning: device_id -> pinned cert DER.
public protocol TrustStore {
    func pin(deviceID: String, certificateDER: [UInt8]) throws
    func pinned(deviceID: String) -> [UInt8]?
    func evaluate(deviceID: String, presentedDER: [UInt8]) -> Trust
    func unpin(deviceID: String)
}

/// Thread-safe in-memory TOFU store.
public final class InMemoryTrustStore: TrustStore, @unchecked Sendable {
    private let lock = NSLock()
    private var pins: [String: [UInt8]] = [:]

    public init() {}

    public func pin(deviceID: String, certificateDER: [UInt8]) throws {
        lock.lock(); defer { lock.unlock() }
        pins[deviceID] = certificateDER
    }
    public func pinned(deviceID: String) -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        return pins[deviceID]
    }
    public func evaluate(deviceID: String, presentedDER: [UInt8]) -> Trust {
        lock.lock(); defer { lock.unlock() }
        guard let known = pins[deviceID] else { return .unknown }
        return known == presentedDER ? .trusted : .changed
    }
    public func unpin(deviceID: String) {
        lock.lock(); defer { lock.unlock() }
        pins.removeValue(forKey: deviceID)
    }
}
