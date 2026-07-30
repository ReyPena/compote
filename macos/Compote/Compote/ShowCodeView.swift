import SwiftUI

/// M3 — Show the code (§5.3, §6-B). The QR is the hero (real CoreImage code that
/// encodes `compote://pair?...` built from this Mac's own `DeviceIdentity`); the
/// SAS grouped code is the no-camera fallback beneath it, and this Mac's name +
/// address supports the phone's add-by-IP rung. A live countdown to token expiry
/// and a "Show a new code" refresh round it out. Displaying the QR IS the Mac's
/// consent — no second confirm on the QR path.
struct ShowCodeView: View {
    @Environment(OnboardingModel.self) private var onboarding
    @Environment(\.compoteSnapshotMode) private var snapshotMode

    /// Drives the countdown display + TTL auto-refresh (1 Hz).
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var now = Date()
    /// Reveals this Mac's raw `host:port` behind the manual "Enter address instead" path (A3): the
    /// primary view shows only the friendly device name — never the `:0` ephemeral-port artifact.
    @State private var showManualAddress = false

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Scan this with your phone")
                    .font(.compoteDisplay(32))
                Text("Open Compote on your Android phone and tap **Scan QR code**.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            qrHero
            waitingStatus
            noCameraGuidance
            addressBlock

            // `.buttonStyle` needs a hosting window; the offscreen snapshot renderer draws stray bars
            // (and a spurious "unavailable" glyph) for real buttons, so the snapshot path draws static
            // styled labels — the live app always uses the real buttons.
            if snapshotMode {
                HStack(spacing: 12) {
                    Text("Back").font(.headline).foregroundStyle(.secondary)
                    Label("Show a new code", systemImage: "arrow.clockwise")
                        .font(.headline)
                        .padding(.vertical, 6).padding(.horizontal, 16)
                        .background(.quaternary.opacity(0.5), in: .capsule)
                        .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
                }
                .padding(.top, 2)

                Text("Phone not connecting?")
                    .font(.callout)
                    .foregroundStyle(.tint)
            } else {
                HStack(spacing: 12) {
                    Button("Back") { onboarding.advance(to: .localNetwork) }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)

                    Button {
                        onboarding.regenerate()
                        now = Date()
                    } label: {
                        Label("Show a new code", systemImage: "arrow.clockwise")
                            .font(.headline)
                            .padding(.vertical, 2)
                    }
                    .compoteGlassButton()
                }
                .padding(.top, 2)

                Button("Phone not connecting?") { onboarding.openDoctor() }
                    .buttonStyle(.link)
                    .font(.callout)
            }

            #if DEBUG
            debugScenarioEntry
            #endif
        }
        .padding(36)
        .frame(maxWidth: 560)
        .compoteGlass(cornerRadius: 28)
        .onReceive(tick) { date in
            now = date
            // TTL auto-refresh: regenerate token/QR/SAS when the countdown hits 0.
            if onboarding.secondsRemaining(now: date) <= 0 {
                onboarding.regenerate()
            }
        }
    }

    // The QR hero, backed by an OPAQUE light container so translucency never
    // washes out the modules (HIG legibility). Quiet zone respected via padding.
    private var qrHero: some View {
        QRCodeView(content: onboarding.qrURI, size: 210)
            .padding(20)
            .background(Color.white, in: .rect(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.black.opacity(0.08)))
            .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
    }

    // A1 (top fix): a neutral, calm "waiting" status — a pulsing AMBER dot (connecting/degraded
    // language, never a red no-entry glyph) + plain text + the honest new-code countdown. No emoji.
    private var waitingStatus: some View {
        HStack(spacing: 8) {
            PulsingDot(color: Compote.Palette.statusAmber, animated: !snapshotMode)
                .accessibilityHidden(true)
            Text("Waiting for your phone…")
                .foregroundStyle(.secondary)
            Text("·")
                .foregroundStyle(.tertiary)
            Text("new code in \(onboarding.countdownString(now: now))")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Waiting for your phone. New code in \(onboarding.countdownString(now: now)).")
    }

    // No-camera path: there is deliberately NO pre-connection code here — a real pairing code (SAS)
    // can only be derived once a phone connects and the commit-reveal completes (PROTOCOL.md §5.1),
    // and it is shown on the next screen. Instead, guide the user to dial this Mac by address.
    private var noCameraGuidance: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "keyboard")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text("No camera? On your phone tap **Enter address instead**, then use **Enter address instead** here to read this Mac's address. You'll then check a matching code on both devices.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 420, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    #if DEBUG
    // Debug scenario entry (mirrors Android's): stands up the in-process loopback initiator and
    // drives the responder screens through each real outcome — no phone needed.
    private var debugScenarioEntry: some View {
        VStack(spacing: 6) {
            Text("DEBUG — simulate a phone (loopback):")
                .font(.caption2).foregroundStyle(.tertiary)
            HStack(spacing: 8) {
                Button("SAS pair") { onboarding.startLoopbackPairing(.pin) }
                Button("QR pair") { onboarding.startLoopbackPairing(.qr) }
                Button("Reject") { onboarding.startLoopbackPairing(.reject) }
                Button("Identity changed") { onboarding.startLoopbackPairing(.identityChanged) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.top, 4)
    }
    #endif

    // A3: the primary view shows the FRIENDLY device name only ("Rey's MacBook Pro"). The raw
    // `host:port` (and the `:0` ephemeral-port artifact, which reads as broken) is hidden behind the
    // manual "Enter address instead" reveal, and only ever shown once a real port has been bound.
    private var addressBlock: some View {
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "laptopcomputer")
                    .foregroundStyle(Compote.Palette.tealText)
                    .accessibilityHidden(true)
                Text(onboarding.deviceName)
                    .font(.callout.weight(.semibold))
            }

            // In snapshots the `.link` button renders as a stray bar without a hosting window, and the
            // deliberate still shows the friendly-name-only primary view — so the reveal is live-only.
            if !snapshotMode {
                Button {
                    showManualAddress.toggle()
                } label: {
                    Text(showManualAddress ? "Hide address" : "Enter address instead")
                }
                .buttonStyle(.link)
                .font(.callout)

                if showManualAddress {
                    Text(onboarding.hasResolvedAddress ? onboarding.addressString
                                                       : "Finding this Mac's address…")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .transition(.opacity)
                }
            }
        }
        .padding(.top, 2)
        .animation(.smooth(duration: 0.2), value: showManualAddress)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("This Mac: \(onboarding.deviceName)")
    }
}

/// A small pulsing status dot — an indeterminate, calm "in-progress" cue that reads as *waiting*, not
/// *blocked* (unlike a red no-entry glyph). Static in the snapshot path (no animation without a
/// hosting run loop) so stills capture a clean, solid dot.
struct PulsingDot: View {
    var color: Color = Compote.Palette.statusAmber
    var animated: Bool = true

    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .opacity(animated ? (pulsing ? 0.35 : 1) : 1)
            .scaleEffect(animated ? (pulsing ? 0.82 : 1) : 1)
            .animation(animated ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : nil,
                       value: pulsing)
            .onAppear { if animated { pulsing = true } }
    }
}
