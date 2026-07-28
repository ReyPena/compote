# Compote Transport Core (Swift) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the tractable, fully-verifiable Swift mirror of the JVM transport's non-network pieces — device identity (P-256 self-signed cert), the TOFU trust store (in-memory + file-backed), and capability negotiation + a Session model — so both platforms share identical transport semantics before the network/TLS layer is built.

**Architecture:** A new `CompoteTransport` Swift library target in the existing `macos/CompoteProtocol` Swift package, depending on the merged `CompoteProtocol` target plus `swift-certificates` (X.509) and `swift-crypto` (P-256 keys). It intentionally contains NO networking: TLS via Network.framework/`SecIdentity`, streaming frames over `NWConnection`, Bonjour/UDP discovery, and the JVM↔Swift cross-language TLS interop rig are all deferred to a later "2c" sub-project (they carry the real integration risk and deserve isolated attention). Everything here runs and is tested under `swift test` on the Mac.

**Tech Stack:** Swift 6.3, SwiftPM, XCTest; `apple/swift-certificates` (X.509, Apache-2.0), `apple/swift-crypto` (Apache-2.0). Depends on the `CompoteProtocol` target (swift-protobuf `CompoteIdentity`).

**This is sub-project 2b of M1.** It mirrors the non-network half of the already-merged JVM `:core:transport` module (`DeviceIdentity`, `TrustStore`/`Trust`/`InMemoryTrustStore`, `FileTrustStore`, capability negotiation, `Session`) so the two platforms have byte-for-byte compatible trust and negotiation semantics. The network layer + cross-language TLS interop is sub-project 2c.

## Global Constraints

Verbatim from `docs/superpowers/specs/2026-07-22-android-mac-companion-design.md`, and mirroring the merged JVM `:core:transport` contracts for parity:

- **Own protocol, not KDE Connect.** No KDE Connect code/identifiers/interop. Clean-room.
- **`device_id` is a stable per-install identifier INDEPENDENT of the cert** (default: a random UUID string), so a reinstall producing a new cert under the same `device_id` is detectable as `CHANGED`.
- **Cert:** EC **P-256 (secp256r1)**, self-signed, ECDSA-with-SHA256, subject `CN=<deviceId>`. (Matches the JVM side's now-explicit P-256 curve — required for the future 2c cross-language TLS interop.)
- **Trust (TOFU):** `Trust { trusted, unknown, changed }`; store keyed by `device_id`; `TRUSTED` iff the presented cert's DER bytes equal the pinned cert's DER; `CHANGED` iff a *different* cert is presented for a `device_id` that already has a pin; `UNKNOWN` iff no pin. **Byte comparison over DER encoding**, never object identity.
- **Capability negotiation:** `(local.outgoing ∩ peer.incoming) ∪ (local.incoming ∩ peer.outgoing)` — capabilities usable in at least one direction. (Identical to the merged JVM `Handshake.negotiate`.)
- **Thread-safety:** the trust stores may be shared across concurrent connection tasks, so their mutable state must be safe under concurrent access (the JVM side uses concurrent maps + synchronized file mutation; mirror that intent).
- **FileTrustStore robustness:** persist each pin as DER; on load, SKIP a corrupt/unparseable entry rather than crashing; REJECT a `device_id` containing control chars (`\t`/`\n`/`\r`) at pin time (it is peer-influenced and would corrupt the index format).
- **No GPL/copyleft deps.** `swift-certificates` and `swift-crypto` are Apache-2.0 — allowed. Only permissive deps.
- **Package conventions:** extend the existing `macos/CompoteProtocol/Package.swift` (Swift tools 5.9+, `.macOS(.v13)`); tests via `swift test` from `macos/CompoteProtocol`.

---

## File Structure

```
macos/CompoteProtocol/Package.swift                 # add swift-certificates + swift-crypto deps; add CompoteTransport lib + test targets
macos/CompoteProtocol/Sources/CompoteTransport/
  DeviceIdentity.swift    # P-256 keypair + self-signed X.509 cert (swift-certificates) + stable UUID device_id + DER accessors
  TrustStore.swift        # Trust enum + TrustStore protocol + InMemoryTrustStore (thread-safe)
  FileTrustStore.swift    # persistent DER-backed TrustStore (skip-corrupt, reject control chars)
  Negotiation.swift       # Session struct + capability negotiation over CompoteIdentity
macos/CompoteProtocol/Tests/CompoteTransportTests/
  DeviceIdentityTests.swift  TrustStoreTests.swift  FileTrustStoreTests.swift  NegotiationTests.swift
```

Each file has one responsibility and depends only on `CompoteProtocol` types and earlier files here. Networking (`NWConnection`/TLS/`SecIdentity`), streaming frames over a socket, and discovery are deliberately absent — they are sub-project 2c.

---

### Task 1: Package deps + `DeviceIdentity` (P-256 self-signed cert)

**Files:**
- Modify: `macos/CompoteProtocol/Package.swift`
- Create: `macos/CompoteProtocol/Sources/CompoteTransport/DeviceIdentity.swift`
- Test: `macos/CompoteProtocol/Tests/CompoteTransportTests/DeviceIdentityTests.swift`

**Interfaces:**
- Produces: `public struct DeviceIdentity` with `public let deviceID: String`, `public let privateKey: P256.Signing.PrivateKey`, `public let certificate: X509.Certificate`, `public var certificateDER: [UInt8] { get }` (DER bytes of the cert), and `public static func generate(deviceID: String = UUID().uuidString, notValidBefore: Date = Date(), lifetime: TimeInterval = 3650*24*3600) throws -> DeviceIdentity`.

- [ ] **Step 1: Add dependencies and targets to `Package.swift`**

Edit `macos/CompoteProtocol/Package.swift` so it reads exactly:
```swift
// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CompoteProtocol",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "CompoteProtocol", targets: ["CompoteProtocol"]),
        .library(name: "CompoteTransport", targets: ["CompoteTransport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.28.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
    ],
    targets: [
        .target(
            name: "CompoteProtocol",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        .testTarget(name: "CompoteProtocolTests", dependencies: ["CompoteProtocol"]),
        .target(
            name: "CompoteTransport",
            dependencies: [
                "CompoteProtocol",
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .testTarget(name: "CompoteTransportTests", dependencies: ["CompoteTransport"]),
    ]
)
```
Note: if `swift-certificates 1.5.0` or `swift-crypto 3.0.0` fails to resolve, use the latest compatible release (both remain Apache-2.0) and note it in the report — do not switch libraries.

- [ ] **Step 2: Write the failing test**

`macos/CompoteProtocol/Tests/CompoteTransportTests/DeviceIdentityTests.swift`:
```swift
import XCTest
import Crypto
import X509
@testable import CompoteTransport

final class DeviceIdentityTests: XCTestCase {
    func testGeneratesSelfSignedP256CertBoundToDeviceID() throws {
        let id = try DeviceIdentity.generate(deviceID: "dev-123")
        XCTAssertEqual(id.deviceID, "dev-123")
        // subject CN carries the deviceID, and issuer == subject (self-signed)
        XCTAssertEqual(id.certificate.subject, id.certificate.issuer)
        XCTAssertTrue(String(describing: id.certificate.subject).contains("dev-123"))
        // P-256 public key
        XCTAssertNotNil(P256.Signing.PublicKey(id.certificate.publicKey))
        // DER is non-empty and stable across two reads
        XCTAssertFalse(id.certificateDER.isEmpty)
        XCTAssertEqual(id.certificateDER, id.certificateDER)
    }

    func testDistinctGenerationsHaveDistinctDeviceIDsAndCerts() throws {
        let a = try DeviceIdentity.generate()
        let b = try DeviceIdentity.generate()
        XCTAssertNotEqual(a.deviceID, b.deviceID)
        XCTAssertNotEqual(a.certificateDER, b.certificateDER)
    }
}
```

- [ ] **Step 3: Run test to verify it fails**

Run: `cd macos/CompoteProtocol && swift test --filter DeviceIdentityTests; cd ../..`
Expected: FAIL — "cannot find 'DeviceIdentity' in scope" (and dependency resolution downloads swift-certificates/swift-crypto on first build).

- [ ] **Step 4: Write the implementation**

`macos/CompoteProtocol/Sources/CompoteTransport/DeviceIdentity.swift`:
```swift
import Foundation
import Crypto
import X509
import SwiftASN1

/// A device's stable identity: a per-install id plus a P-256 keypair and a self-signed X.509 cert.
public struct DeviceIdentity {
    public let deviceID: String
    public let privateKey: P256.Signing.PrivateKey
    public let certificate: Certificate

    public var certificateDER: [UInt8] {
        var serializer = DER.Serializer()
        // Certificate is DER-serializable; force-try is safe for a well-formed cert we just built.
        try! serializer.serialize(certificate)
        return serializer.serializedBytes
    }

    public static func generate(
        deviceID: String = UUID().uuidString,
        notValidBefore: Date = Date(),
        lifetime: TimeInterval = 3650 * 24 * 3600
    ) throws -> DeviceIdentity {
        let key = P256.Signing.PrivateKey()
        let certKey = Certificate.PrivateKey(key)
        let name = try DistinguishedName { CommonName(deviceID) }
        let cert = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: certKey.publicKey,
            notValidBefore: notValidBefore,
            notValidAfter: notValidBefore.addingTimeInterval(lifetime),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: nil))
            },
            issuerPrivateKey: certKey
        )
        return DeviceIdentity(deviceID: deviceID, privateKey: key, certificate: cert)
    }
}
```

- [ ] **Step 5: Run test to verify it passes**

Run: `cd macos/CompoteProtocol && swift test --filter DeviceIdentityTests; cd ../..`
Expected: PASS (2 tests). If `P256.Signing.PublicKey(certificate.publicKey)` doesn't compile against the installed swift-certificates, substitute the library's documented conversion (e.g. `Certificate.PublicKey` → `P256.Signing.PublicKey`) and note it; do not drop the P-256 assertion — instead assert the cert's `signatureAlgorithm == .ecdsaWithSHA256` and that the public key round-trips as P-256 by another documented API.

- [ ] **Step 6: Commit**

```bash
git add macos/CompoteProtocol/Package.swift macos/CompoteProtocol/Package.resolved \
        macos/CompoteProtocol/Sources/CompoteTransport/DeviceIdentity.swift \
        macos/CompoteProtocol/Tests/CompoteTransportTests/DeviceIdentityTests.swift
git commit -m "feat(transport-swift): device identity with P-256 self-signed cert"
```

---

### Task 2: `TrustStore` — TOFU trust model (thread-safe in-memory)

**Files:**
- Create: `macos/CompoteProtocol/Sources/CompoteTransport/TrustStore.swift`
- Test: `macos/CompoteProtocol/Tests/CompoteTransportTests/TrustStoreTests.swift`

**Interfaces:**
- Produces: `public enum Trust { case trusted, unknown, changed }`; `public protocol TrustStore { func pin(deviceID: String, certificateDER: [UInt8]); func pinned(deviceID: String) -> [UInt8]?; func evaluate(deviceID: String, presentedDER: [UInt8]) -> Trust; func unpin(deviceID: String) }`; `public final class InMemoryTrustStore: TrustStore` (thread-safe via an internal lock).

- [ ] **Step 1: Write the failing test**

`macos/CompoteProtocol/Tests/CompoteTransportTests/TrustStoreTests.swift`:
```swift
import XCTest
@testable import CompoteTransport

final class TrustStoreTests: XCTestCase {
    func testUnknownUntilPinned() {
        let s = InMemoryTrustStore()
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [1, 2, 3]), .unknown)
        XCTAssertNil(s.pinned(deviceID: "A"))
    }
    func testTrustedWhenSameBytes() {
        let s = InMemoryTrustStore()
        s.pin(deviceID: "A", certificateDER: [1, 2, 3])
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [1, 2, 3]), .trusted)
    }
    func testChangedWhenDifferentBytesForSameID() {
        let s = InMemoryTrustStore()
        s.pin(deviceID: "A", certificateDER: [1, 2, 3])
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [9, 9, 9]), .changed)
    }
    func testUnpinResetsToUnknown() {
        let s = InMemoryTrustStore()
        s.pin(deviceID: "A", certificateDER: [1, 2, 3])
        s.unpin(deviceID: "A")
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [1, 2, 3]), .unknown)
    }
    func testConcurrentPinsAllPresent() {
        let s = InMemoryTrustStore()
        let group = DispatchGroup()
        for i in 0..<200 {
            DispatchQueue.global().async(group: group) {
                s.pin(deviceID: "dev-\(i)", certificateDER: [UInt8(i % 256)])
            }
        }
        group.wait()
        for i in 0..<200 {
            XCTAssertEqual(s.evaluate(deviceID: "dev-\(i)", presentedDER: [UInt8(i % 256)]), .trusted)
        }
    }
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd macos/CompoteProtocol && swift test --filter TrustStoreTests; cd ../..`
Expected: FAIL — "cannot find 'InMemoryTrustStore' / 'Trust' in scope".

- [ ] **Step 3: Write the implementation**

`macos/CompoteProtocol/Sources/CompoteTransport/TrustStore.swift`:
```swift
import Foundation

public enum Trust: Equatable {
    case trusted
    case unknown
    case changed
}

/// Trust-on-first-use pinning: device_id -> pinned cert DER.
public protocol TrustStore {
    func pin(deviceID: String, certificateDER: [UInt8])
    func pinned(deviceID: String) -> [UInt8]?
    func evaluate(deviceID: String, presentedDER: [UInt8]) -> Trust
    func unpin(deviceID: String)
}

/// Thread-safe in-memory TOFU store.
public final class InMemoryTrustStore: TrustStore {
    private let lock = NSLock()
    private var pins: [String: [UInt8]] = [:]

    public init() {}

    public func pin(deviceID: String, certificateDER: [UInt8]) {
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
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd macos/CompoteProtocol && swift test --filter TrustStoreTests; cd ../..`
Expected: PASS (5 tests).

- [ ] **Step 5: Commit**

```bash
git add macos/CompoteProtocol/Sources/CompoteTransport/TrustStore.swift \
        macos/CompoteProtocol/Tests/CompoteTransportTests/TrustStoreTests.swift
git commit -m "feat(transport-swift): thread-safe TOFU trust store"
```

---

### Task 3: `FileTrustStore` — persistent, hardened

**Files:**
- Create: `macos/CompoteProtocol/Sources/CompoteTransport/FileTrustStore.swift`
- Test: `macos/CompoteProtocol/Tests/CompoteTransportTests/FileTrustStoreTests.swift`

**Interfaces:**
- Consumes: `Trust`/`TrustStore` (Task 2).
- Produces: `public final class FileTrustStore: TrustStore` — `public init(directory: URL) throws`; persists each pin as a `<sha256(deviceID)>.der` file plus an `index.tsv` mapping the hash to the device_id; reloads pins on init, SKIPPING any entry whose `.der` fails to read; `pin` throws `TrustStoreError.invalidDeviceID` if the device_id contains a control character (`\t`/`\n`/`\r`). Thread-safe (internal lock). Same `evaluate` semantics as `InMemoryTrustStore`.

- [ ] **Step 1: Write the failing test**

`macos/CompoteProtocol/Tests/CompoteTransportTests/FileTrustStoreTests.swift`:
```swift
import XCTest
@testable import CompoteTransport

final class FileTrustStoreTests: XCTestCase {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("compote-fts-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func testPinsSurviveReload() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileTrustStore(directory: dir).pin(deviceID: "peer/with:odd*chars", certificateDER: [1, 2, 3])
        let reloaded = try FileTrustStore(directory: dir)
        XCTAssertEqual(reloaded.evaluate(deviceID: "peer/with:odd*chars", presentedDER: [1, 2, 3]), .trusted)
    }

    func testUnpinRemovesFromDisk() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        try s.pin(deviceID: "p", certificateDER: [1])
        s.unpin(deviceID: "p")
        XCTAssertEqual(try FileTrustStore(directory: dir).evaluate(deviceID: "p", presentedDER: [1]), .unknown)
    }

    func testCorruptDerFileDoesNotCrashConstruction() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        try s.pin(deviceID: "good", certificateDER: [1, 2, 3])
        // drop a garbage .der + bogus index line
        try Data([0xFF, 0xFF]).write(to: dir.appendingPathComponent("deadbeef.der"))
        // construction must not throw, and the valid pin still loads
        let reloaded = try FileTrustStore(directory: dir)
        XCTAssertEqual(reloaded.evaluate(deviceID: "good", presentedDER: [1, 2, 3]), .trusted)
    }

    func testPinRejectsControlCharsInDeviceID() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        XCTAssertThrowsError(try s.pin(deviceID: "bad\nid", certificateDER: [1]))
    }
}
```
(Note: `pin` now `throws`; update the `TrustStore` protocol call sites accordingly — see Step 3.)

- [ ] **Step 2: Run test to verify it fails**

Run: `cd macos/CompoteProtocol && swift test --filter FileTrustStoreTests; cd ../..`
Expected: FAIL — "cannot find 'FileTrustStore' in scope".

- [ ] **Step 3: Write the implementation**

First, make `pin` throwing on the protocol so a rejected device_id is expressible. Edit `TrustStore.swift`'s protocol + `InMemoryTrustStore` to `func pin(deviceID:certificateDER:) throws` (InMemoryTrustStore's body stays the same but gains `throws` and never throws). Then:

`macos/CompoteProtocol/Sources/CompoteTransport/FileTrustStore.swift`:
```swift
import Foundation
import Crypto

public enum TrustStoreError: Error, Equatable {
    case invalidDeviceID
}

/// File-backed TOFU store. Each pin is a `<sha256(deviceID)>.der`; `index.tsv` maps hash -> deviceID.
public final class FileTrustStore: TrustStore {
    private let dir: URL
    private let lock = NSLock()
    private var pins: [String: [UInt8]] = [:]      // deviceID -> DER
    private var hashes: [String: String] = [:]     // hash -> deviceID

    public init(directory: URL) throws {
        self.dir = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let indexURL = directory.appendingPathComponent("index.tsv")
        guard let text = try? String(contentsOf: indexURL, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]); let deviceID = String(parts[1])
            let derURL = directory.appendingPathComponent("\(hash).der")
            // skip corrupt/unreadable entries rather than crashing
            guard let data = try? Data(contentsOf: derURL) else { continue }
            pins[deviceID] = [UInt8](data)
            hashes[hash] = deviceID
        }
    }

    private func hash(_ deviceID: String) -> String {
        SHA256.hash(data: Data(deviceID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func rewriteIndex() {
        let text = hashes.map { "\($0.key)\t\($0.value)" }.joined(separator: "\n")
        try? text.write(to: dir.appendingPathComponent("index.tsv"), atomically: true, encoding: .utf8)
    }

    public func pin(deviceID: String, certificateDER: [UInt8]) throws {
        if deviceID.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) {
            throw TrustStoreError.invalidDeviceID
        }
        lock.lock(); defer { lock.unlock() }
        let h = hash(deviceID)
        try? Data(certificateDER).write(to: dir.appendingPathComponent("\(h).der"))
        pins[deviceID] = certificateDER
        hashes[h] = deviceID
        rewriteIndex()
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
        let h = hash(deviceID)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(h).der"))
        pins.removeValue(forKey: deviceID)
        hashes.removeValue(forKey: h)
        rewriteIndex()
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd macos/CompoteProtocol && swift test --filter FileTrustStoreTests; cd ../..`
Expected: PASS (4 tests). If making `pin` throwing broke the `InMemoryTrustStore` tests from Task 2, update those call sites to `try` (InMemoryStore's `pin` never actually throws).

- [ ] **Step 5: Commit**

```bash
git add macos/CompoteProtocol/Sources/CompoteTransport/TrustStore.swift \
        macos/CompoteProtocol/Sources/CompoteTransport/FileTrustStore.swift \
        macos/CompoteProtocol/Tests/CompoteTransportTests/FileTrustStoreTests.swift \
        macos/CompoteProtocol/Tests/CompoteTransportTests/TrustStoreTests.swift
git commit -m "feat(transport-swift): file-backed persistent trust store (hardened)"
```

---

### Task 4: `Negotiation` — capability negotiation + `Session`

**Files:**
- Create: `macos/CompoteProtocol/Sources/CompoteTransport/Negotiation.swift`
- Test: `macos/CompoteProtocol/Tests/CompoteTransportTests/NegotiationTests.swift`

**Interfaces:**
- Consumes: `CompoteIdentity` (from `CompoteProtocol`); `Trust` (Task 2).
- Produces: `public struct Session: Equatable { public let peer: CompoteIdentity; public let negotiated: Set<String>; public let trust: Trust }`; `public enum Negotiation { public static func negotiate(local: CompoteIdentity, peer: CompoteIdentity) -> Set<String> }` computing `(local.outgoing ∩ peer.incoming) ∪ (local.incoming ∩ peer.outgoing)` — identical to the merged JVM `Handshake.negotiate`.

- [ ] **Step 1: Write the failing test**

`macos/CompoteProtocol/Tests/CompoteTransportTests/NegotiationTests.swift`:
```swift
import XCTest
import CompoteProtocol
@testable import CompoteTransport

final class NegotiationTests: XCTestCase {
    private func identity(_ id: String, incoming: [String], outgoing: [String]) -> CompoteIdentity {
        var i = CompoteIdentity()
        i.deviceID = id
        i.deviceType = .desktop
        i.protocolVersion = 1
        i.incomingCapabilities = incoming
        i.outgoingCapabilities = outgoing
        return i
    }

    func testNegotiatesBidirectionalCapabilities() {
        let local = identity("l", incoming: ["sms", "clipboard"], outgoing: ["battery"])
        let peer = identity("p", incoming: ["battery"], outgoing: ["sms"])
        // local can send battery (peer receives); local can receive sms (peer sends)
        XCTAssertEqual(Negotiation.negotiate(local: local, peer: peer), Set(["battery", "sms"]))
    }

    func testSessionHoldsPeerNegotiatedAndTrust() {
        let peer = identity("p", incoming: [], outgoing: [])
        let s = Session(peer: peer, negotiated: Set(["battery"]), trust: .trusted)
        XCTAssertEqual(s.peer.deviceID, "p")
        XCTAssertEqual(s.negotiated, Set(["battery"]))
        XCTAssertEqual(s.trust, .trusted)
    }
}
```
Note: confirm the swift-protobuf accessor for `device_id` is `deviceID` (swift-protobuf lowerCamelCases `device_id`); if the generated property differs, use the actual generated name and note it — do not change the `.proto`.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd macos/CompoteProtocol && swift test --filter NegotiationTests; cd ../..`
Expected: FAIL — "cannot find 'Negotiation' / 'Session' in scope".

- [ ] **Step 3: Write the implementation**

`macos/CompoteProtocol/Sources/CompoteTransport/Negotiation.swift`:
```swift
import Foundation
import CompoteProtocol

/// The outcome of a paired connection: who the peer is, what was negotiated, and how trusted.
public struct Session: Equatable {
    public let peer: CompoteIdentity
    public let negotiated: Set<String>
    public let trust: Trust
    public init(peer: CompoteIdentity, negotiated: Set<String>, trust: Trust) {
        self.peer = peer
        self.negotiated = negotiated
        self.trust = trust
    }
}

public enum Negotiation {
    /// Capabilities usable in at least one direction (mirrors the JVM Handshake.negotiate).
    public static func negotiate(local: CompoteIdentity, peer: CompoteIdentity) -> Set<String> {
        let canSend = Set(local.outgoingCapabilities).intersection(peer.incomingCapabilities)
        let canReceive = Set(local.incomingCapabilities).intersection(peer.outgoingCapabilities)
        return canSend.union(canReceive)
    }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd macos/CompoteProtocol && swift test --filter NegotiationTests; cd ../..`
Expected: PASS (2 tests).

- [ ] **Step 5: Run the whole package suite (exit criterion)**

Run: `cd macos/CompoteProtocol && swift test; cd ../..`
Expected: all `CompoteProtocolTests` (from the Foundation) AND all `CompoteTransportTests` pass. This is the sub-project's definition of done: a Swift transport core (identity, trust store in-memory + persistent, capability negotiation + Session) with semantics matching the merged JVM `:core:transport`, all green under `swift test`.

- [ ] **Step 6: Commit**

```bash
git add macos/CompoteProtocol/Sources/CompoteTransport/Negotiation.swift \
        macos/CompoteProtocol/Tests/CompoteTransportTests/NegotiationTests.swift
git commit -m "feat(transport-swift): capability negotiation and Session model"
```

---

## Self-Review

**Spec coverage (against spec §5.2/§5.3 and JVM `:core:transport` parity):**
- P-256 self-signed cert + stable UUID device_id independent of cert → Task 1. ✓ (matches the JVM DeviceIdentity's now-explicit P-256 curve)
- TOFU trust model TRUSTED/UNKNOWN/CHANGED by DER byte-compare, thread-safe → Task 2. ✓ (mirrors JVM `Trust`/`TrustStore`/`InMemoryTrustStore`)
- Persistent trust store, skip-corrupt-on-load, reject control chars in device_id → Task 3. ✓ (mirrors JVM `FileTrustStore` + the hardening from the JVM final-review fix pass)
- Capability negotiation `(out∩in)∪(in∩out)` + Session → Task 4. ✓ (mirrors JVM `Handshake.negotiate` + `Session`)
- Deferred to sub-project 2c (correctly out of scope, explicitly stated): Network.framework TLS + `SecIdentity` from the self-signed cert, streaming frames over `NWConnection`, Bonjour/UDP discovery, and the JVM↔Swift cross-language TLS interop rig (the highest-risk integration).

**Placeholder scan:** No TBD/TODO; every code and command step is complete. The only conditionals are the dependency-version fallback (Task 1 Step 1) and the swift-protobuf/swift-certificates accessor-name checks (Task 1 Step 5, Task 4 Step 1) — each with an explicit "use the real generated name, note it, don't change the schema/library" instruction, mirroring how the Foundation handled the `serializedBytes` vs `serializedData` nuance.

**Type consistency:** `DeviceIdentity(deviceID, privateKey, certificate, certificateDER, generate())`, `Trust{trusted,unknown,changed}`, `TrustStore.{pin(throws),pinned,evaluate,unpin}`, `InMemoryTrustStore`, `FileTrustStore(directory:)`, `TrustStoreError.invalidDeviceID`, `Negotiation.negotiate`, `Session(peer,negotiated,trust)` — names consistent across tasks. Note: `pin` becomes `throws` in Task 3 and Task 2's call sites are updated in the same task (flagged in Task 3 Step 4). DER byte comparison and the negotiation formula are byte-for-byte the JVM semantics, which the future 2c interop rig will rely on.

**Environment note:** pure Swift/SwiftPM under the existing Xcode 26.4.1 toolchain (`swift test` from `macos/CompoteProtocol`); no Android SDK, no Network.framework, no emulator required for this sub-project.
