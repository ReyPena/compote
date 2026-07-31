import SwiftUI

/// Onboarding window host: renders the M1 → M2 → M3 pairing displayer flow on
/// Liquid Glass. The colorful backdrop exists so the glass material reads as
/// genuinely translucent (and so screenshots show real compositing).
struct OnboardingView: View {
    @Environment(OnboardingModel.self) private var onboarding
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ZStack {
            // A calm, neutral cool field so the frosted glass reads as genuinely
            // translucent (fully-neutral glass direction). No brand wash — the neutral
            // slate accent enters through the CTA tint + the glass material, not here.
            OnboardingBackdrop()

            stepScroll
        }
        .frame(minWidth: 660, minHeight: 640)
        .animation(.smooth(duration: 0.35), value: onboarding.step)
    }

    /// The step card, wrapped in a `ScrollView` so a tall screen — chiefly the Connected hub, but also
    /// Show-code / pairing on a short window — never clips now that the window is user-resizable (not
    /// locked to `.contentSize`). The `GeometryReader` `minHeight` keeps a short card (Welcome) centered
    /// vertically while a tall one grows and scrolls; a scrollbar appears on overflow. Gated on
    /// `HubLayout.scrollWrapped` so the regression self-test can enforce the wrap. The backdrop stays
    /// fixed behind the scrolling content.
    @ViewBuilder private var stepScroll: some View {
        if HubLayout.scrollWrapped {
            GeometryReader { proxy in
                ScrollView {
                    stepContainer
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
            }
        } else {
            stepContainer
        }
    }

    private var stepContainer: some View {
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
            case .connected:
                ConnectedView(
                    onDisconnect: { onboarding.disconnect() },
                    onReconnect: { onboarding.reconnect() },
                    onForget: { onboarding.forgetPeer() },
                    onDone: { dismissWindow(id: "onboarding") },
                    onAskCapability: { onboarding.requestCapability($0) },
                    onDismissNotification: { onboarding.dismissMirroredNotification($0) },
                    onSendFile: { onboarding.presentSendPanel() },
                    onDropFiles: { onboarding.sendDroppedFiles($0) },
                    onCancelTransfer: { onboarding.cancelTransfer() })
                    .environment(onboarding.photoGallery)
                    .environment(onboarding.messages)
                    .environment(onboarding.contacts)
            case .doctor:
                ConnectionDoctorView(
                    deviceName: onboarding.deviceName,
                    host: onboarding.host, port: onboarding.port,
                    onBack: { onboarding.advance(to: .showCode) })
            }
        }
        .padding(40)
    }
}

/// The neutral onboarding field (page background + a soft cool-neutral gradient over
/// it), so frosted Liquid Glass reads as genuinely translucent. Deliberately neutral
/// — no brand wash, no coral Seam. Follows the effective appearance via the palette
/// assets (light: soft cool neutral; dark: near-black).
struct OnboardingBackdrop: View {
    var body: some View {
        ZStack {
            Compote.Palette.pageBackground
            // A faint neutral highlight→shadow so the glass has something to refract
            // without introducing a hue. White lifts the top-leading, the slate CTA
            // at a low opacity cools the trailing edge.
            LinearGradient(
                colors: [Color.white.opacity(0.14),
                         Color.clear,
                         Compote.Palette.cta.opacity(0.10)],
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
