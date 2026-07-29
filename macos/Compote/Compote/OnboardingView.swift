import SwiftUI

/// M1 onboarding shell (Task 1: structural placeholder rendered on Liquid Glass).
/// Real M1→M3 content lands in Task 2. The colorful backdrop exists purely so the
/// glass material is visibly translucent during verification screenshots.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            // Backdrop: lets the glass card read as genuinely translucent.
            LinearGradient(
                colors: [Color(red: 0.36, green: 0.20, blue: 0.62),
                         Color(red: 0.11, green: 0.42, blue: 0.66),
                         Color(red: 0.16, green: 0.55, blue: 0.44)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            CompoteGlassContainer(spacing: 24) {
                VStack(spacing: 22) {
                    Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                        .font(.system(size: 46, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.primary)
                        .padding(.top, 4)

                    VStack(spacing: 8) {
                        Text("Welcome to Compote")
                            .font(.system(.largeTitle, design: .rounded).weight(.semibold))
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
                        // Task 2 wires the M1 → M2 transition.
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
            .padding(40)
        }
        .frame(minWidth: 640, minHeight: 520)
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
