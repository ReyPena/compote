import SwiftUI

/// Onboarding window host: renders the M1 → M2 → M3 pairing displayer flow on
/// Liquid Glass. The colorful backdrop exists so the glass material reads as
/// genuinely translucent (and so screenshots show real compositing).
struct OnboardingView: View {
    @Environment(OnboardingModel.self) private var onboarding
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ZStack {
            // A calm, warm-analogous field (plum → fig → apricot, muted) so the glass
            // reads as genuinely translucent. Deliberately NOT the cool purple→blue
            // AI-default this replaces, and NOT the coral Seam (which is reserved for
            // the union moment). The brand shows through the accent tint + glass, not here.
            OnboardingBackdrop()

            CompoteGlassContainer(spacing: 24) {
                switch onboarding.step {
                case .welcome:      WelcomeView()
                case .localNetwork: LocalNetworkPrimingView()
                case .showCode:     ShowCodeView()
                case .pairing:
                    PairingView(
                        onFinish: { dismissWindow(id: "onboarding") },
                        onRetry: { onboarding.retryPairing() },
                        onForgetAndPairAgain: { onboarding.forgetAndPairAgain() },
                        onDismiss: { onboarding.dismissPairing() },
                        onOpenDoctor: { onboarding.openDoctor() }
                    )
                    .environment(onboarding.pairing)
                case .doctor:
                    ConnectionDoctorView(
                        deviceName: onboarding.deviceName,
                        host: onboarding.host, port: onboarding.port,
                        onBack: { onboarding.advance(to: .showCode) })
                }
            }
            .padding(40)
        }
        .frame(minWidth: 660, minHeight: 640)
        .animation(.smooth(duration: 0.35), value: onboarding.step)
    }
}

/// The warm-analogous onboarding field (plum → fig → apricot over the surface base),
/// so Liquid Glass reads as genuinely translucent. Warm arc, not the cool purple→blue
/// default; never the coral Seam. Follows the system appearance via the palette assets.
struct OnboardingBackdrop: View {
    var body: some View {
        ZStack {
            Compote.Palette.surface
            LinearGradient(
                colors: [Compote.Palette.mulberry.opacity(0.70),
                         Compote.Palette.fig.opacity(0.60),
                         Compote.Palette.apricot.opacity(0.65)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .ignoresSafeArea()
    }
}

/// M1 — Onboarding welcome. Keeps the Task-1 content; the primary action now uses
/// the Liquid Glass (prominent) button style and drives the M1 → M2 transition.
struct WelcomeView: View {
    @Environment(OnboardingModel.self) private var onboarding

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                .font(.system(size: 46, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.primary)
                .padding(.top, 4)

            VStack(spacing: 8) {
                Text("Welcome to Compote")
                    .font(.compoteDisplay(40))
                Text("Let's connect your Android phone. This takes about a minute and everything stays on your local network.")
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 460)
            }

            VStack(alignment: .leading, spacing: 12) {
                planRow("1.circle.fill", "Pair with a code on your phone")
                planRow("2.circle.fill", "Grant a few features on the phone")
                planRow("3.circle.fill", "Done — it reconnects automatically")
            }
            .padding(.vertical, 4)

            Button {
                onboarding.advance(to: .localNetwork)
            } label: {
                Text("Get started")
                    .font(.headline)
                    .frame(minWidth: 180)
                    .padding(.vertical, 4)
            }
            .compoteGlassButton(prominent: true)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 4)
        }
        .padding(40)
        .frame(maxWidth: 560)
        .compoteGlass(cornerRadius: 28)
    }

    private func planRow(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
            Text(text).font(.body)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: 380, alignment: .leading)
    }
}
