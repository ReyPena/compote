import Foundation
import Network
import CompoteProtocol
import CompoteTransport

/// A handle to the kept-open, post-pair control channel: the same mutual-TLS transport the handshake
/// ran over (so any bytes already buffered after the last pairing frame are preserved), plus the
/// underlying `NWConnection` for liveness monitoring + teardown. `RealPairingSession` hands one of
/// these to `LiveSession` on a successful pair instead of cancelling the socket.
///
/// `@unchecked Sendable`: `NWConnection` isn't `Sendable`, but it is used only from the listener
/// queue / the session's own read thread, never concurrently mutated.
struct LiveChannel: @unchecked Sendable {
    /// The blocking frame transport over the live connection (reused from pairing — do NOT rewrap the
    /// `NWConnection`, which would drop `FramedConnection`'s buffered bytes).
    let transport: FrameTransport
    /// The live connection, for `stateUpdateHandler` liveness + `cancel()` on teardown. Nil in the
    /// in-memory self-test path (no socket; drop is detected purely via the read loop / EOF).
    let connection: NWConnection?
}

/// Owns a persistent post-pair session: runs a background receive loop that routes incoming
/// `Envelope`s (handling `Battery`, ignoring unknown bodies forward-compatibly) and monitors
/// liveness (transport `.failed`/`.cancelled` + a read/heartbeat idle timeout). On any drop it fires
/// `onDrop` exactly once; `end()` tears the channel down idempotently with no socket/thread leak.
///
/// The read loop runs on a dedicated `Thread` (not the global pool) because `readFrame()` blocks for
/// the session's lifetime. Callbacks are `@Sendable` and hop to the main actor at the call site.
final class LiveSession: @unchecked Sendable {
    private let channel: LiveChannel
    private let onBattery: @Sendable (BatteryReading) -> Void
    private let onDrop: @Sendable () -> Void

    private let lock = NSLock()
    private var ended = false
    private var droppedOnce = false
    private var readThread: Thread?
    private var heartbeat: DispatchSourceTimer?

    /// Heartbeat cadence — a `Ping` write every `heartbeatInterval` keeps the channel warm and turns
    /// a dead peer into a prompt write error (→ drop) rather than waiting on the read idle timeout.
    private static let heartbeatInterval: TimeInterval = 25

    /// Creates and immediately starts the session. `sendHeartbeat` is disabled by the in-memory
    /// self-test (its pipe has no reader to drain writes).
    init(channel: LiveChannel,
         sendHeartbeat: Bool = true,
         onBattery: @escaping @Sendable (BatteryReading) -> Void,
         onDrop: @escaping @Sendable () -> Void) {
        self.channel = channel
        self.onBattery = onBattery
        self.onDrop = onDrop
        start(sendHeartbeat: sendHeartbeat)
    }

    private func start(sendHeartbeat: Bool) {
        // Fast-path liveness: transport-level failure/cancel surfaces here well before a read timeout.
        channel.connection?.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.drop()
            default: break
            }
        }

        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "app.compote.livesession.read"
        thread.stackSize = 512 * 1024
        lock.lock(); readThread = thread; lock.unlock()
        thread.start()

        if sendHeartbeat { startHeartbeat() }
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.compote.livesession.hb"))
        timer.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval)
        timer.setEventHandler { [weak self] in self?.sendPing() }
        lock.lock(); heartbeat = timer; lock.unlock()
        timer.resume()
    }

    private func sendPing() {
        if isEnded { return }
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        env.ping = CompotePing()
        do { try channel.transport.writeFrame(env) }
        catch { drop() }   // a dead peer / broken socket surfaces as a write failure → paired-offline.
    }

    private func readLoop() {
        while true {
            if isEnded { return }
            let env: CompoteEnvelope?
            do {
                env = try channel.transport.readFrame()
            } catch {
                // Genuine transport error OR the read idle timeout (peer went silent) → treat as drop.
                drop()
                return
            }
            guard let env else { drop(); return }   // clean EOF at a frame boundary
            route(env)
        }
    }

    /// Routes one received envelope. Only `Battery` is acted on today; every other body (including
    /// unknown/future ones, which decode to `nil`) is ignored so the loop is forward-compatible.
    /// Exposed for the self-test.
    func route(_ env: CompoteEnvelope) {
        switch env.body {
        case .battery(let b):
            onBattery(BatteryReading(level: Int(min(b.level, 100)), charging: b.charging, low: b.low))
        default:
            break   // ping / identity / pairing / unknown — nothing to do on the control channel.
        }
    }

    private var isEnded: Bool { lock.lock(); defer { lock.unlock() }; return ended }

    /// Fires `onDrop` at most once, then tears down. Called on transport failure, EOF, read timeout,
    /// or a failed heartbeat write.
    private func drop() {
        lock.lock()
        if droppedOnce { lock.unlock(); return }
        droppedOnce = true
        lock.unlock()
        onDrop()
        end()
    }

    /// Idempotent teardown: stop the heartbeat, cancel the socket (unblocking the read loop), and let
    /// the read thread unwind. No join (the thread exits on the next loop check / read error).
    func end() {
        lock.lock()
        if ended { lock.unlock(); return }
        ended = true
        let hb = heartbeat
        heartbeat = nil
        lock.unlock()
        hb?.cancel()
        channel.connection?.stateUpdateHandler = { _ in }
        channel.connection?.cancel()
    }
}
