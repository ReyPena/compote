import Foundation
import Network

/// A detected USB-tethering link between this Mac and the phone.
///
/// When the user turns on **USB tethering** on Android, the phone brings up an RNDIS/NCM USB-Ethernet
/// interface that appears on macOS as a wired-Ethernet interface. The phone is the DHCP server/gateway
/// on a fixed private subnet (`192.168.42.0/24`, phone = `192.168.42.129`). Both ends then have IPs on
/// that link and can open TCP sockets — the SAME pinned-mTLS session Compote already uses over Wi-Fi.
///
/// This is a **transport/discovery** fact, NOT a trust input: pairing/pinning/capabilities are
/// unchanged (see `UsbDialer`, which adopts a peer over USB ONLY on a pinned `.ready`). Display-only.
struct UsbLink: Equatable, Sendable {
    /// The macOS interface the tether appeared on (e.g. `en6`, `bridge100`). Diagnostic only — never a
    /// trust input and never logged with any address.
    var interfaceName: String
    /// The Mac's own IPv4 on the tether subnet (e.g. `192.168.42.87`).
    var localAddress: String
    /// The phone's gateway IP to dial (`192.168.42.129` for Android's RNDIS tether). The primary
    /// direct-IP USB discovery target — mDNS across the RNDIS link is a bonus, never relied upon.
    var gateway: String

    /// Android's fixed RNDIS/USB-tether subnet prefix. A local address in this range on a
    /// non-loopback interface is the strong, collision-free signal that USB tethering is up (normal
    /// Wi-Fi/LAN subnets never use `192.168.42.x`).
    static let tetherPrefix = "192.168.42."
    /// The phone's fixed gateway address on the RNDIS tether.
    static let phoneGateway = "192.168.42.129"

    /// The TCP port to dial on the gateway for the direct-IP USB path. There is no protocol-fixed port
    /// (the phone binds ephemerally + advertises via mDNS on Wi-Fi), so the USB direct-IP dial uses a
    /// documented default the phone side also honours on the tether interface (coordinated with the
    /// Android USB affordance). If mDNS traverses the RNDIS link, a resolved port supersedes this.
    /// MUST match Android's `UsbTether.USB_TETHER_PORT` (the phone's `TetherListener` bind port).
    static let defaultCompotePort: UInt16 = 51780
}

/// One network interface as seen by the tether detector — a tiny, `Sendable` projection of a
/// `getifaddrs` entry so `UsbLinkDetector` is pure and unit-testable with injected interfaces.
struct NetInterface: Equatable, Sendable {
    var name: String
    var ipv4: String
    var isLoopback: Bool
    var isUp: Bool
    var isWiFi: Bool
}

/// Pure detection of a USB-tether link from a set of interfaces (no I/O — testable with a fake list),
/// plus a live `getifaddrs` scan for the shipping monitor.
enum UsbLinkDetector {
    /// Returns a `UsbLink` iff some up, non-loopback, non-Wi-Fi interface holds an address in the
    /// Android RNDIS tether subnet (`192.168.42.0/24`). Wi-Fi (`en0`) is excluded so a phone whose
    /// hotspot happened to hand the Mac a `192.168.42.x` over Wi-Fi is never mistaken for USB. The
    /// gateway is the phone's fixed `.129` (never the Mac's own `.129`, which is skipped).
    static func detect(interfaces: [NetInterface]) -> UsbLink? {
        for iface in interfaces {
            guard iface.isUp, !iface.isLoopback, !iface.isWiFi else { continue }
            guard iface.ipv4.hasPrefix(UsbLink.tetherPrefix) else { continue }
            guard iface.ipv4 != UsbLink.phoneGateway else { continue }   // that's the phone, not us.
            return UsbLink(interfaceName: iface.name, localAddress: iface.ipv4,
                           gateway: UsbLink.phoneGateway)
        }
        return nil
    }

    /// Live scan of the current interfaces via `getifaddrs`, then `detect`. `en0`/`en1` are treated as
    /// Wi-Fi (the Mac's primary radios) and excluded from the USB match.
    static func scan() -> UsbLink? {
        detect(interfaces: currentInterfaces())
    }

    /// Enumerates the host's up IPv4 interfaces (name + address + loopback/Wi-Fi flags). Mirrors the
    /// `getifaddrs` walk in `ListenerService.primaryIPv4`; addresses are handled locally and NEVER
    /// logged.
    static func currentInterfaces() -> [NetInterface] {
        var out: [NetInterface] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let addr = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard !addr.isEmpty else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            out.append(NetInterface(
                name: name,
                ipv4: addr,
                isLoopback: (flags & IFF_LOOPBACK) != 0,
                isUp: (flags & IFF_UP) == IFF_UP,
                // en0/en1 are the Mac's built-in Wi-Fi/Ethernet radios; the USB tether is a *different*
                // interface. Treating en0/en1 as Wi-Fi keeps the tether match off the primary radio.
                isWiFi: name == "en0" || name == "en1"))
        }
        return out
    }
}

/// Observes USB-tether link availability, firing `onChange` on every appear/disappear/change. Abstract
/// so the connectivity coordinator can be driven by a fake in the self-test with no real interfaces.
@MainActor
protocol UsbLinkMonitoring: AnyObject {
    /// Fired on the main actor whenever the detected link changes (nil ⇒ no USB tether).
    var onChange: ((UsbLink?) -> Void)? { get set }
    /// Begins monitoring; emits the current link once via `onChange`.
    func start()
    /// Stops monitoring (idempotent).
    func stop()
}

/// Shipping monitor: an `NWPathMonitor` restricted to `.wiredEthernet` re-triggers a `getifaddrs`
/// re-scan on every path change, so a tether plugged/unplugged is noticed promptly. The scan (not the
/// path) is authoritative — `NWPathMonitor` alone can't tell us the tether subnet/address.
@MainActor
final class NWUsbLinkMonitor: UsbLinkMonitoring {
    var onChange: ((UsbLink?) -> Void)?

    private let monitor = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
    private let queue = DispatchQueue(label: "app.compote.usb.linkmonitor")
    private var started = false
    private var last: UsbLink?

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] _ in
            // A wired-ethernet path changed — re-scan interfaces off the monitor queue, then publish
            // any change on the main actor.
            let link = UsbLinkDetector.scan()
            Task { @MainActor in self?.publish(link) }
        }
        monitor.start(queue: queue)
        // Emit the current state immediately (the tether may already be up at launch).
        publish(UsbLinkDetector.scan())
    }

    func stop() {
        guard started else { return }
        started = false
        monitor.cancel()
    }

    private func publish(_ link: UsbLink?) {
        guard link != last else { return }
        last = link
        onChange?(link)
    }
}
