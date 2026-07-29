import SwiftUI

/// M3 — Show the code (§5.3, §6-B). The QR is the hero (real CoreImage code that
/// encodes `compote://pair?...` built from this Mac's own `DeviceIdentity`); the
/// SAS grouped code is the no-camera fallback beneath it, and this Mac's name +
/// address supports the phone's add-by-IP rung. A live countdown to token expiry
/// and a "Show a new code" refresh round it out. Displaying the QR IS the Mac's
/// consent — no second confirm on the QR path.
struct ShowCodeView: View {
    @Environment(OnboardingModel.self) private var onboarding

    /// Drives the countdown display + TTL auto-refresh (1 Hz).
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var now = Date()

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Scan this with your phone")
                    .font(.system(.title, design: .rounded).weight(.semibold))
                Text("Open Compote on your Android phone and tap **Scan QR code**.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            qrHero
            waitingStatus
            sasFallback
            addressBlock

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

    private var waitingStatus: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Waiting for your phone…")
                .foregroundStyle(.secondary)
            Text("·")
                .foregroundStyle(.tertiary)
            Text("new code in \(onboarding.countdownString(now: now))")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    // No-camera fallback: the grouped SAS in large, high-contrast type on an
    // opaque container that guarantees contrast (§4 / HIG). Read digit-by-digit.
    private var sasFallback: some View {
        VStack(spacing: 8) {
            Text("No camera? Use this code instead:")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(onboarding.sasCode)
                .font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                .kerning(2)
                .foregroundStyle(.primary)
                .padding(.horizontal, 26).padding(.vertical, 12)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.12)))
                .accessibilityLabel(Text(onboarding.sasAccessibilityLabel))
        }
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

    private var addressBlock: some View {
        VStack(spacing: 2) {
            Text(onboarding.deviceName)
                .font(.callout.weight(.semibold))
            Text(onboarding.addressString)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("This Mac: \(onboarding.deviceName), address \(onboarding.addressString)")
    }
}
