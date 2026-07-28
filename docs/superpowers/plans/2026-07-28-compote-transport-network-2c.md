# Compote Transport Network + Cross-Language Interop (2c) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Put the two already-merged transport cores on the wire and prove they interoperate — Swift Network.framework TLS 1.3 mutual auth with a `SecIdentity` built from the self-signed device cert, streaming frames over `NWConnection`, a Swift connection→Session assembly mirroring the JVM's, Bonjour discovery, and finally a JVM↔Swift cross-language TLS handshake over localhost.

**Architecture:** Extends the Swift `CompoteTransport` target with a network layer built on Network.framework. Trust is enforced by a **pin-only verify block** (`sec_protocol_options_set_verify_block` that byte-compares the presented leaf cert's DER against the TOFU-pinned DER), so default PKIX/SecTrust chain validation is bypassed — which (per the 2b final-review notes) makes BasicConstraints/EKU/SAN moot and lets the existing CA=true self-signed cert stand. The JVM side already has its TLS stack (`:core:transport` `Tls`/`Connection`); the cross-language task drives the real Kotlin stack against the real Swift stack over localhost.

**Tech Stack:** Swift 6.3, Network.framework, Security framework (`SecIdentity`/`SecPKCS12Import`/`sec_identity_t`/`sec_protocol_*`), swift-crypto/swift-certificates (already deps), XCTest. JVM side: the merged `:core:transport` (Kotlin, javax.net.ssl), Gradle.

> **RISK NOTE (read before executing).** Task 1 (`SecIdentity` from a self-signed cert for Network.framework) is the crux of this whole sub-project and is genuine API-discovery work, not transcription — Apple provides no clean public API to build a `SecIdentity` from a separately-generated cert+key. It is written **approach-guided**: candidate approaches, a concrete pass/fail test target, and an explicit instruction to **report BLOCKED (with the exact errors) rather than fake-verify or ship an insecure `trust-all` shortcut**. Tasks 2–5 are specified at the interface + test-target level because their exact Network.framework code depends on the API shape Task 1 establishes; after Task 1 lands, refine 2–5's step-level code against the real API before executing them.

## Global Constraints

Verbatim from the spec and the merged transport cores (for parity):
- **Own protocol, not KDE Connect.** Clean-room. No KDE Connect code/identifiers.
- **TLS 1.3, mutual auth**, per-device self-signed P-256 cert; the dialer is the TLS client.
- **Trust = pin-only.** The verify block returns success iff the presented leaf cert's DER **byte-equals** the TOFU-pinned DER for the expected `device_id` (outgoing), else fails the handshake; incoming links accept at TLS and evaluate `Trust` at the app layer after the identity exchange — mirroring the JVM `PinningTrustManager`/`Connection.establish` split exactly. **Never** a `trust-all`/`sec_protocol_verify` that unconditionally returns true.
- **Framing:** length-prefixed (varint) protobuf `Envelope` (reuse `CompoteProtocol.FrameCodec`); `maxFrameBytes = 16 MiB`.
- **Capability negotiation:** `(local.outgoing ∩ peer.incoming) ∪ (local.incoming ∩ peer.outgoing)` (reuse `Negotiation.negotiate`).
- **Cross-language parity (the point of Task 5):** pinned bytes must equal on-wire bytes across JVM↔Swift; both produce canonical DER, so `cert.encoded` (JVM) and `certificateDER` (Swift) are the same bytes — the interop rig must assert this rather than assume it.
- **No GPL/copyleft deps.** Network/Security are system frameworks; swift-crypto/swift-certificates are Apache-2.0.
- **Local-network TCC (macOS 15+):** Network.framework Bonjour/local connections trigger the Local Network privacy prompt; tests must run on `127.0.0.1`/loopback where possible to avoid the prompt, and the code must detect `NWError`/`.waiting(PolicyDenied)` states rather than hang (spec constraint #4).

---

## File Structure

```
macos/CompoteProtocol/Sources/CompoteTransport/
  SecIdentityFactory.swift   # DeviceIdentity -> sec_identity_t (the crux; Task 1)
  TlsEndpoint.swift          # NWListener (server) + NWConnection (client) with TLS 1.3 + pin verify block (Task 1)
  FramedConnection.swift     # send/receive Envelope frames over an established NWConnection (Task 2)
  NetworkConnection.swift    # establish(...) -> Session: startup + identity handshake + trust eval (Task 3)
  BonjourDiscovery.swift     # NWListener advertise + NWBrowser browse, behind Discovery (Task 4)
macos/CompoteProtocol/Tests/CompoteTransportTests/
  SecIdentityTests.swift  TlsLoopbackTests.swift  FramedConnectionTests.swift
  NetworkConnectionTests.swift  BonjourDiscoveryTests.swift
tools/interop/
  run-jvm-tls-server.sh      # launches a JVM :core:transport TLS server for the interop rig (Task 5)
  InteropHarness…            # Swift XCTest (or executable) client that drives JVM<->Swift TLS (Task 5)
```

---

### Task 1 (CRUX GATE): `SecIdentity` from the self-signed cert + Swift↔Swift mutual TLS

**Files:**
- Create: `macos/CompoteProtocol/Sources/CompoteTransport/SecIdentityFactory.swift`
- Create: `macos/CompoteProtocol/Sources/CompoteTransport/TlsEndpoint.swift`
- Test: `macos/CompoteProtocol/Tests/CompoteTransportTests/SecIdentityTests.swift`
- Test: `macos/CompoteProtocol/Tests/CompoteTransportTests/TlsLoopbackTests.swift`

**Interfaces:**
- Consumes: `DeviceIdentity` (`.privateKey: P256.Signing.PrivateKey`, `.certificate: Certificate`, `.certificateDER: [UInt8]`, `.deviceID`), `TrustStore`/`Trust` (2b), `CompoteProtocol`.
- Produces: `enum SecIdentityFactory { static func makeSecIdentity(from identity: DeviceIdentity) throws -> SecIdentity }`; `struct TlsEndpoint` with `static func listen(identity: DeviceIdentity, trustStore: TrustStore, expectedDeviceID: String?, on port: UInt16, ready: @escaping (UInt16) -> Void, onConnection: @escaping (NWConnection) -> Void) throws -> NWListener` and `static func connect(identity: DeviceIdentity, trustStore: TrustStore, expectedDeviceID: String?, host: String, port: UInt16) -> NWConnection`. Both install a TLS 1.3 `NWProtocolTLS` options set with the local `sec_identity_t` (from `makeSecIdentity`) and a **pin verify block** enforcing the DER byte-compare per the Global Constraints.

**This task is a GATE. Its definition of done is a green Swift↔Swift loopback mutual-TLS test. If `SecIdentity` construction cannot be made to work, report BLOCKED with the exact API errors — do not ship a `trust-all` verify block to force a pass.**

- [ ] **Step 1: Write the pass/fail test target FIRST (RED), so success is unambiguous**

`macos/CompoteProtocol/Tests/CompoteTransportTests/SecIdentityTests.swift`:
```swift
import XCTest
import Security
@testable import CompoteTransport

final class SecIdentityTests: XCTestCase {
    func testBuildsSecIdentityFromDeviceIdentity() throws {
        let id = try DeviceIdentity.generate(deviceID: "sec-1")
        let secID = try SecIdentityFactory.makeSecIdentity(from: id)
        // The identity yields back a certificate whose DER equals the DeviceIdentity's DER.
        var certRef: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(secID, &certRef), errSecSuccess)
        let der = SecCertificateCopyData(try XCTUnwrap(certRef)) as Data
        XCTAssertEqual([UInt8](der), id.certificateDER,
                       "SecIdentity's cert DER must equal the DeviceIdentity cert DER (on-wire == pinned)")
    }
}
```

`macos/CompoteProtocol/Tests/CompoteTransportTests/TlsLoopbackTests.swift`:
```swift
import XCTest
import Network
@testable import CompoteTransport

final class TlsLoopbackTests: XCTestCase {
    func testMutualTlsWithMatchingPinsConnects() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore(); try serverStore.pin(deviceID: "cli", certificateDER: client.certificateDER)
        let clientStore = InMemoryTrustStore(); try clientStore.pin(deviceID: "srv", certificateDER: server.certificateDER)

        let listening = expectation(description: "listening")
        var boundPort: UInt16 = 0
        let connected = expectation(description: "server accepted a connection")
        let listener = try TlsEndpoint.listen(
            identity: server, trustStore: serverStore, expectedDeviceID: "cli", on: 0,
            ready: { port in boundPort = port; listening.fulfill() },
            onConnection: { conn in conn.stateUpdateHandler = { if case .ready = $0 { connected.fulfill() } }
                                    conn.start(queue: .global()) }
        )
        wait(for: [listening], timeout: 5)

        let client Conn = TlsEndpoint.connect(identity: client, trustStore: clientStore, expectedDeviceID: "srv",
                                              host: "127.0.0.1", port: boundPort)
        let clientReady = expectation(description: "client TLS ready")
        clientConn.stateUpdateHandler = { if case .ready = $0 { clientReady.fulfill() }
                                          if case .failed(let e) = $0 { XCTFail("client failed: \(e)") } }
        clientConn.start(queue: .global())
        wait(for: [clientReady, connected], timeout: 10)
        clientConn.cancel(); listener.cancel()
    }

    func testClientRejectsServerWhosePinChanged() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let impostor = try DeviceIdentity.generate(deviceID: "srv") // same id, different cert
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore()
        let clientStore = InMemoryTrustStore(); try clientStore.pin(deviceID: "srv", certificateDER: impostor.certificateDER)

        let listening = expectation(description: "listening"); var boundPort: UInt16 = 0
        let listener = try TlsEndpoint.listen(identity: server, trustStore: serverStore, expectedDeviceID: nil, on: 0,
            ready: { p in boundPort = p; listening.fulfill() },
            onConnection: { c in c.start(queue: .global()) })
        wait(for: [listening], timeout: 5)

        let clientConn = TlsEndpoint.connect(identity: client, trustStore: clientStore, expectedDeviceID: "srv",
                                             host: "127.0.0.1", port: boundPort)
        let failed = expectation(description: "client handshake fails on changed pin")
        clientConn.stateUpdateHandler = { st in
            if case .failed = st { failed.fulfill() }
            if case .ready = st { XCTFail("handshake must NOT succeed against a changed pin") }
        }
        clientConn.start(queue: .global())
        wait(for: [failed], timeout: 10)
        clientConn.cancel(); listener.cancel()
    }
}
```
(Fix the typo `client Conn`→`clientConn` when transcribing — it's split here only by markdown wrapping.)

- [ ] **Step 2: Run the tests to confirm RED**

Run: `cd macos/CompoteProtocol && swift test --filter 'SecIdentityTests|TlsLoopbackTests'; cd ../..`
Expected: FAIL — `SecIdentityFactory` / `TlsEndpoint` not found.

- [ ] **Step 3: Implement `SecIdentityFactory` (THE CRUX — approach-guided)**

Goal: turn a `DeviceIdentity` (swift-crypto `P256.Signing.PrivateKey` + swift-certificates `Certificate`) into a `SecIdentity` that Network.framework can use as the local identity. There is no single public API for this; use the first approach that works and document what you used:

**Approach A — PKCS#12 round-trip via `SecPKCS12Import` (preferred; no keychain persistence):**
1. Get the private key as PKCS#8 DER: `identity.privateKey.derRepresentation` (swift-crypto `P256.Signing.PrivateKey` exposes `derRepresentation`).
2. Build an in-memory PKCS#12 (`.p12`) blob bundling the cert DER + the key with a throwaway passphrase. If swift-certificates exposes a PKCS#12 writer (e.g. a `PKCS12` / `PKCS12Bundle` type), use it. If it does not, build the PKCS#12 with the Security framework: create a `SecCertificate` via `SecCertificateCreateWithData(nil, Data(certificateDER) as CFData)` and a `SecKey` via `SecKeyCreateWithData(keyData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate] , &err)` (keyData = the EC private key in ANSI X9.63 form, `identity.privateKey.x963Representation`), then export a PKCS#12 — note macOS lacks a public "SecKeychainItemExport to p12 without keychain" path, which is why Approach A may need swift-certificates' writer.
3. `SecPKCS12Import(p12Data, [kSecImportExportPassphrase: pass], &items)`; pull `kSecImportItemIdentity` from `items[0]` → that is your `SecIdentity`.

**Approach B — transient keychain identity (fallback if no in-memory PKCS#12 writer):**
1. `SecKeyCreateWithData` for the P-256 private key (as in A.2) and `SecCertificateCreateWithData` for the cert.
2. `SecItemAdd` the key and the cert (label them uniquely with the deviceID); then `SecIdentityCreateWithCertificate(nil, cert, &identity)` (which finds the matching key in the keychain).
3. Provide a `cleanup()`/`deinit` that `SecItemDelete`s both items so tests don't leak keychain entries. Prefer a data-protection keychain / access group scoped to the app so it works unsandboxed in tests.

Write `SecIdentityFactory.makeSecIdentity(from:)` returning the `SecIdentity` (throwing a descriptive error on any `errSec*` failure). Do NOT swallow `errSec*` codes — surface them. The Step-1 `SecIdentityTests` asserts the resulting identity's cert DER equals `certificateDER`, which validates the round-trip regardless of approach.

**If neither approach yields a usable `SecIdentity` after genuine effort: STOP and report BLOCKED** with the exact `errSec*`/API errors and which approaches you tried. Do not proceed to a `trust-all` verify block.

- [ ] **Step 4: Implement `TlsEndpoint` with the pin verify block**

`TlsEndpoint.listen`/`connect` build `NWParameters(tls: <options>, tcp: .init())` where the TLS options are an `NWProtocolTLS.Options()` with:
- `sec_protocol_options_set_local_identity(opts.securityProtocolOptions, sec_identity_create(secIdentity)!)` — the local identity from Step 3.
- `sec_protocol_options_set_min_tls_protocol_version(..., .TLSv13)` and max `.TLSv13`.
- For the server, `sec_protocol_options_set_peer_authentication_required(..., true)` (mutual auth — request the client cert).
- A **pin verify block** via `sec_protocol_options_set_verify_block(opts, { metadata, secTrust, complete in ... }, queue)`:
  - Extract the presented leaf cert: `let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()`; `SecTrustGetCertificateAtIndex(trust, 0)` (or `SecTrustCopyCertificateChain` on newer OS) → leaf `SecCertificate`; `SecCertificateCopyData` → DER bytes.
  - If `expectedDeviceID != nil` (outgoing): `complete(trustStore.evaluate(deviceID: expectedDeviceID!, presentedDER: der) != .changed)` — i.e. proceed on TRUSTED/UNKNOWN, FAIL on CHANGED. (Mirrors the JVM `PinningTrustManager`.)
  - If `expectedDeviceID == nil` (incoming): capture the presented DER for the app layer and `complete(true)` (accept at TLS; `NetworkConnection` evaluates trust after the identity exchange in Task 3).
  - Never call `complete(true)` unconditionally when `expectedDeviceID` is non-nil.
- `listen` creates an `NWListener(using: params, on: .init(rawValue: port)!)`, sets `stateUpdateHandler` (call `ready(actualPort)` on `.ready`, surfacing `port == 0` → the OS-assigned `listener.port`), and `newConnectionHandler = onConnection`.

- [ ] **Step 5: Run the tests to confirm GREEN**

Run: `cd macos/CompoteProtocol && swift test --filter 'SecIdentityTests|TlsLoopbackTests'; cd ../..`
Expected: PASS — `SecIdentityTests` (1) + `TlsLoopbackTests` (2: matching-pin connects, changed-pin fails). The changed-pin test proving a real handshake FAILURE (not a silent accept) is the security-critical assertion. If the handshake hangs, check the Local Network TCC state and that both sides pin TLS 1.3 + the server requires peer auth.

- [ ] **Step 6: Commit**

```bash
git add macos/CompoteProtocol/Sources/CompoteTransport/SecIdentityFactory.swift \
        macos/CompoteProtocol/Sources/CompoteTransport/TlsEndpoint.swift \
        macos/CompoteProtocol/Tests/CompoteTransportTests/SecIdentityTests.swift \
        macos/CompoteProtocol/Tests/CompoteTransportTests/TlsLoopbackTests.swift
git commit -m "feat(transport-swift): SecIdentity + Network.framework mutual TLS with pin verify"
```

> **After Task 1 lands green, refine Tasks 2–5 below against the actual `NWConnection`/TLS API surface that Task 1 established, then execute them. If Task 1 is BLOCKED, stop and escalate — Tasks 2–5 depend on it.**

---

### Task 2: `FramedConnection` — Envelope frames over `NWConnection`

**Files:** Create `FramedConnection.swift`; Test `FramedConnectionTests.swift`.

**Interfaces:**
- Consumes: an established `NWConnection` (Task 1), `CompoteProtocol.FrameCodec` (buffer framing) + `CompoteEnvelope`.
- Produces: `final class FramedConnection` with `func send(_ env: CompoteEnvelope, completion: @escaping (Error?) -> Void)` and `func receive(_ handler: @escaping (Result<CompoteEnvelope, Error>) -> Void)` (reads one length-prefixed frame: read the uvarint length via incremental `connection.receive(minimumIncompleteLength:maximumLength:)`, then the body, then `CompoteEnvelope(serializedBytes:)`); enforces `maxFrameBytes`.

**Test target (deliverable):** over a Task-1 loopback mutual-TLS pair, send a `CompoteEnvelope` (ping) from client→server and assert the server's `receive` yields an equal envelope; assert an oversize declared length is rejected. (Refine the exact `NWConnection.receive` chunking code once Task 1 fixes the API shape.)

---

### Task 3: `NetworkConnection.establish` → `Session`

**Files:** Create `NetworkConnection.swift`; Test `NetworkConnectionTests.swift`.

**Interfaces:**
- Consumes: `FramedConnection` (Task 2), `Negotiation`/`Session`/`Trust`/`TrustStore` (2b), the presented-peer-cert DER captured by the Task-1 verify block.
- Produces: `enum NetworkConnection { static func establish(connection: NWConnection, localIdentity: CompoteIdentity, trustStore: TrustStore, presentedPeerDER: [UInt8], completion: @escaping (Result<Session, Error>) -> Void) }` — exchanges `Identity` envelopes via `FramedConnection`, computes `trust = trustStore.evaluate(deviceID: peer.deviceID, presentedDER: presentedPeerDER)` and `negotiated = Negotiation.negotiate(local, peer)`, returns `Session(peer, negotiated, trust)`. Mirrors the JVM `Connection.establish` contract EXACTLY, including: **does not reject CHANGED itself on incoming links — the caller drops CHANGED** (carry the same doc contract the JVM side carries).

**Test target (deliverable):** loopback mutual TLS + establish on both sides → both get `Session` with correct `peer.deviceID`, `.trusted`, and negotiated caps; an incoming side with a mismatched pin yields `Session.trust == .changed`.

---

### Task 4: `BonjourDiscovery` — advertise + browse behind `Discovery`

**Files:** Create `BonjourDiscovery.swift`; Test `BonjourDiscoveryTests.swift`.

**Interfaces:**
- Produces: `final class BonjourDiscovery` conforming to the same `Discovery` contract as the JVM side (advertise `deviceID` + TCP port; browse yields `DiscoveredPeer(deviceID, host, port)`), using `NWListener` with an `NWListener.Service(name:type:)` of type `_compote._tcp` and TXT record carrying `deviceID`, and `NWBrowser(for: .bonjourWithTXTRecord(type: "_compote._tcp", domain: nil), using: .tcp)`.

**Test target (deliverable):** advertise then browse on loopback discovers the advertised `deviceID` + port within a timeout. Note: Bonjour on macOS may trigger the Local Network TCC prompt in some environments — if the CI/headless run can't grant it, mark the test as requiring local-network entitlement and gate it (document, do not delete), and keep the manual add-by-IP path (Task 1 `connect(host:port:)`) as the always-available fallback.

---

### Task 5: JVM↔Swift cross-language TLS interop rig (the payoff)

**Files:** Create `tools/interop/run-jvm-tls-server.sh` + a Swift interop test/executable; may add a tiny JVM test-support main in `:core:transport`.

**Interfaces / deliverable:** a rig where the **real JVM `:core:transport` `Tls` server** (self-signed cert, `PinningTrustManager`, `needClientAuth=true`, TLS 1.3) and the **real Swift `TlsEndpoint` client** complete a mutual-TLS 1.3 handshake over `127.0.0.1`, exchange `Identity` envelopes via each side's framing, and each computes a `Session` with `trust == TRUSTED` when the other's cert DER is pre-pinned.

**Approach:** the JVM side exports its cert DER + listens on a port (a small Gradle-runnable main or test that prints the port + writes its cert DER to a temp file); the Swift interop test reads the JVM cert DER, pins it, connects via `TlsEndpoint.connect`, runs `NetworkConnection.establish`, and asserts `Session.trust == .trusted` and the negotiated capabilities. **Critical assertions (the 2b-final-review notes):** (a) the DER the Swift side pins equals the DER the JVM presents on the wire (byte-identical) and (b) the reverse direction (Swift server ↔ JVM client) also succeeds. This is the definition of done for the whole transport layer: the two independent stacks genuinely interoperate.

**Test target:** green cross-language handshake + TRUSTED session in at least the JVM-server/Swift-client direction; document any environment gating (Local Network TCC, port binding). If a fundamental TLS-compatibility mismatch emerges (cipher suites, cert encoding, ALPN), that is important signal — capture it precisely rather than working around it silently.

---

## Self-Review

**Spec coverage (§5.2 transport, §5.3 security, §5.5 connection):**
- Swift TLS 1.3 mutual auth + SecIdentity from self-signed cert → Task 1. ✓ (crux, approach-guided)
- Pin-only DER verify block (TRUSTED/UNKNOWN proceed, CHANGED fails; incoming defers to app layer) → Task 1 + Task 3, mirroring JVM. ✓
- Streaming frames over the connection → Task 2. ✓
- Connection→Session with trust decision, same contract as JVM (caller drops CHANGED) → Task 3. ✓
- Discovery (Bonjour) behind the shared `Discovery` interface + manual-IP fallback → Task 4. ✓
- Cross-language JVM↔Swift interop (the M1 payoff) → Task 5. ✓
- Honors 2b-final-review deferred notes: pin-only verify keeps CA=true moot; asserts pinned==on-wire DER; watches canonical-DER equivalence. ✓

**Placeholder scan:** Task 1 is fully code-specified (test + approach). Tasks 2–5 are deliberately interface + test-target specs (not full transcription) because their step-level code depends on the Network.framework API shape Task 1 establishes — this is called out explicitly in the RISK NOTE and the post-Task-1 instruction, not a hidden TBD. Refine 2–5 to complete code after Task 1 lands.

**Type consistency:** `SecIdentityFactory.makeSecIdentity`, `TlsEndpoint.listen/connect(expectedDeviceID:)`, `FramedConnection.send/receive`, `NetworkConnection.establish → Session`, `BonjourDiscovery`/`DiscoveredPeer` — names align with each other and with the merged 2b types (`DeviceIdentity`, `TrustStore`, `Trust`, `Negotiation`, `Session`) and the JVM contracts they mirror.

**Environment note:** requires the Xcode 26.4.1 toolchain + macOS Network/Security frameworks; loopback tests avoid the Local Network TCC prompt where possible, and Bonjour (Task 4) documents its TCC gating. Task 5 additionally needs the JVM toolchain (Temurin 25 / Gradle) for the cross-language rig.
```
