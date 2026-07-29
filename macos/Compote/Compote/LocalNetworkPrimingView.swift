import SwiftUI

/// M2 — Local-Network priming (§7.2). Explains the *upcoming* macOS Local-Network
/// prompt BEFORE the first browse fires it, spending the "no cloud" trust asset to
/// earn the Allow. Includes the `PolicyDenied` recovery affordance (MR1): a banner
/// + "Open Settings" deep link, shown when access is denied.
struct LocalNetworkPrimingView: View {
    @Environment(OnboardingModel.self) private var onboarding

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "wifi.circle.fill")
                .font(.system(size: 46, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .padding(.top, 4)

            VStack(spacing: 8) {
                Text("Allow local-network access")
                    .font(.compoteDisplay(36))
                Text("In a moment macOS will ask if Compote can find devices on your local network. **Please choose Allow** — it's how your phone and Mac see each other. Compote never sends anything to the internet.")
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 480)
            }

            // A mock of the macOS system dialog so the user recognizes it (§7.2).
            systemPromptMock

            if onboarding.localNetworkGrant == .denied {
                policyDeniedBanner   // MR1
            }

            HStack(spacing: 12) {
                Button("Back") { onboarding.advance(to: .welcome) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)

                Button {
                    onboarding.continueFromPriming()
                } label: {
                    Text("Continue")
                        .font(.headline)
                        .frame(minWidth: 160)
                        .padding(.vertical, 4)
                }
                .compoteGlassButton(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(onboarding.localNetworkGrant == .denied)
            }
            .padding(.top, 4)

            #if DEBUG
            debugGrantToggle
            #endif
        }
        .padding(40)
        .frame(maxWidth: 560)
        .compoteGlass(cornerRadius: 28)
    }

    // A faithful, non-interactive still of the macOS Local-Network alert.
    private var systemPromptMock: some View {
        VStack(spacing: 10) {
            Image(systemName: "app.dashed")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text("“Compote” would like to find and connect to devices on your local network.")
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            HStack(spacing: 10) {
                Text("Don't Allow")
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 5)
                    .background(.quaternary, in: .capsule)
                Text("Allow")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 5)
                    .background(.tint, in: .capsule)
                    .foregroundStyle(.white)
            }
        }
        .padding(18)
        .frame(maxWidth: 340)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.15)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Preview of the macOS local network prompt. Choose Allow when it appears.")
    }

    // MR1 — persistent Local-Network-denied recovery banner + deep link.
    private var policyDeniedBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Compote.Palette.statusAmber)
                .font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Text("Compote can't find devices — Local Network access is off.")
                    .font(.callout.weight(.semibold))
                Text("Open System Settings ▸ Privacy & Security ▸ Local Network and turn Compote on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Settings") { openLocalNetworkSettings() }
                    .buttonStyle(.link)
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: 480, alignment: .leading)
        .background(Compote.Palette.statusAmber.opacity(0.12), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Compote.Palette.statusAmber.opacity(0.4)))
        .accessibilityElement(children: .combine)
    }

    /// Deep link to Privacy & Security ▸ Local Network.
    private func openLocalNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    #if DEBUG
    private var debugGrantToggle: some View {
        HStack(spacing: 10) {
            Text("DEBUG grant:").font(.caption2).foregroundStyle(.tertiary)
            Picker("", selection: Binding(
                get: { onboarding.localNetworkGrant },
                set: { onboarding.localNetworkGrant = $0 }
            )) {
                Text("Undetermined").tag(LocalNetworkGrant.undetermined)
                Text("Granted").tag(LocalNetworkGrant.granted)
                Text("Denied (MR1)").tag(LocalNetworkGrant.denied)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 320)
        }
        .padding(.top, 6)
    }
    #endif
}
