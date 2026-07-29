import SwiftUI

/// The responder pairing screens (design S1′, M5, M6, M7, MR2, MR-mismatch), driven entirely by
/// `PairingCoordinator.phase`. All on Liquid Glass; the SAS code sits on an opaque container so
/// translucency never costs contrast (HIG legibility / §4). Navigation out of terminal states is
/// injected so the view stays shippable and transport-agnostic.
struct PairingView: View {
    @Environment(PairingCoordinator.self) private var coordinator

    /// M6 "Finish" — hand off to the menu bar (close the window).
    var onFinish: () -> Void = {}
    /// MR-mismatch / failure "Try again" — back to M3 with a fresh code.
    var onRetry: () -> Void = {}
    /// MR2 "Forget & pair again" — clears the pin then re-pairs.
    var onForgetAndPairAgain: () -> Void = {}
    /// "Not now" from MR2 — leave unpaired/offline.
    var onDismiss: () -> Void = {}
    /// T′ connection doctor entry.
    var onOpenDoctor: () -> Void = {}

    var body: some View {
        Group {
            switch coordinator.phase {
            case .waitingForPeer, .awaitingLocalConfirm:
                SasConfirmView(onOpenDoctor: onOpenDoctor)      // S1′-a / S1′-b
            case .pairing(let peer):
                PairingProgressView(peer: peer)                 // M5
            case .success(let peer, let fileVaultOff):
                SuccessView(peer: peer, fileVaultOff: fileVaultOff, onFinish: onFinish) // M6 (+M7)
            case .mismatch:
                MismatchView(onRetry: onRetry)                  // MR-mismatch
            case .identityChanged(let peer):
                IdentityChangedView(peer: peer,                 // MR2
                                    onForgetAndPairAgain: onForgetAndPairAgain,
                                    onDismiss: onDismiss)
            case .failed(let reason):
                FailureView(reason: reason, onRetry: onRetry)
            }
        }
        .frame(maxWidth: 560)
        .compoteGlass(cornerRadius: 28)
        .animation(.smooth(duration: 0.3), value: coordinator.phase)
    }
}

// MARK: - S1′ SAS responder confirm (THE choreography screen)

/// S1′-a (waiting) → S1′-b (phone confirmed). The crux of commit-then-reveal: the Mac confirms
/// **second**, so Confirm/Reject stay disabled + announced until the initiator commits (§7.9). On
/// S1′-b the buttons enable, a live announcement fires, and VoiceOver + keyboard focus move to Confirm.
private struct SasConfirmView: View {
    @Environment(PairingCoordinator.self) private var coordinator
    var onOpenDoctor: () -> Void

    @Environment(\.compoteSnapshotMode) private var snapshotMode
    @FocusState private var keyboardFocus: Field?
    @AccessibilityFocusState private var voiceOverFocus: Field?
    private enum Field { case confirm }

    private var isWaiting: Bool {
        if case .waitingForPeer = coordinator.phase { return true }
        return false
    }
    private var sas: String? {
        if case .awaitingLocalConfirm(let s, _) = coordinator.phase { return s }
        return nil
    }
    private var peer: String {
        switch coordinator.phase {
        case .waitingForPeer(let p), .awaitingLocalConfirm(_, let p): return p
        default: return "your phone"
        }
    }

    var body: some View {
        VStack(spacing: 20) {
            Text("Check the code")
                .font(.compoteDisplay(32))

            Text(isWaiting ? "This same code should be on your Mac and phone."
                           : "Your phone confirmed. Do these codes match?")
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            sasCode

            statusLine

            HStack(spacing: 14) {
                // Equal-weight (identical fixed size), both text-labeled — the decision never rests
                // on colour or position alone (§4 / §7.9).
                Button {
                    coordinator.reject()
                } label: {
                    Text("Don't match — Reject")
                        .font(.headline)
                        .frame(width: 210, height: 30)
                }
                .compoteGlassButton()
                .disabled(isWaiting)
                .accessibilityLabel("Reject, the codes don't match")

                confirmButton
            }

            Button("Phone not connecting?", action: onOpenDoctor)
                .buttonStyle(.link)
                .font(.callout)
        }
        .padding(36)
        .accessibilityAction(.escape, onOpenDoctor)
        // Announce the S1′-a / S1′-b live-region text and, on S1′-b, move focus onto Confirm.
        .onChange(of: coordinator.announcement) { _, new in
            guard !new.isEmpty else { return }
            AccessibilityNotification.Announcement(new).post()
        }
        .onChange(of: coordinator.focusConfirmToken) { _, _ in
            keyboardFocus = .confirm
            voiceOverFocus = .confirm
        }
        .onAppear {
            if !coordinator.announcement.isEmpty {
                AccessibilityNotification.Announcement(coordinator.announcement).post()
            }
        }
    }

    // The prominent Confirm. Focus-move modifiers (§7.9) are skipped only in the offscreen snapshot
    // path (they render as a stray bar without a hosting window); the live app always applies them.
    @ViewBuilder private var confirmButton: some View {
        let base = Button {
            coordinator.confirm()
        } label: {
            Text("Codes match — Confirm")
                .font(.headline)
                .frame(width: 210, height: 30)
        }
        .compoteGlassButton(prominent: true)
        .keyboardShortcut(.defaultAction)
        .disabled(isWaiting)
        .accessibilityLabel("Confirm, the codes match")

        if snapshotMode {
            base
        } else {
            base
                .focused($keyboardFocus, equals: .confirm)
                .accessibilityFocused($voiceOverFocus, equals: .confirm)
        }
    }

    private var sasCode: some View {
        Text(sas ?? "• • •   • • •")
            .font(.compoteSAS(52).monospacedDigit())
            .kerning(4)
            .foregroundStyle(.primary)
            .opacity(isWaiting ? 0.35 : 1)
            .padding(.horizontal, 30).padding(.vertical, 16)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)))
            .accessibilityLabel(sas.map(spoken) ?? "Code not shown yet")
    }

    private var statusLine: some View {
        HStack(spacing: 8) {
            if isWaiting {
                ProgressView().controlSize(.small)
                Text("Confirm on your phone first. Waiting for \(peer)…")
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Compote.Palette.success)
                Text("Your phone confirmed — now confirm on your Mac.")
                    .foregroundStyle(.primary)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    /// "8, 2, 2,   6, 4, 6" — read digit-by-digit, longer pause between groups (§7.9).
    private func spoken(_ sas: String) -> String {
        sas.split(separator: " ")
            .map { $0.map(String.init).joined(separator: ", ") }
            .joined(separator: ",   ")
    }
}

// MARK: - M5 pairing in progress

private struct PairingProgressView: View {
    let peer: String
    var body: some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large)
            Text("Pairing with \(peer)…")
                .font(.compoteDisplay(28, weight: .medium))
        }
        .padding(48)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Pairing with \(peer)")
    }
}

// MARK: - M6 success + "here's what lives where"

private struct SuccessView: View {
    let peer: String
    let fileVaultOff: Bool
    var onFinish: () -> Void
    @State private var showFileVaultNotice = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(Compote.Palette.success)
                .accessibilityHidden(true)

            Text("You're paired with \(peer)")
                .font(.compoteDisplay(32))
                .multilineTextAlignment(.center)

            // THE Blend Seam — the signature union moment (§0, §5). Your phone
            // (Mulberry) and your Mac (Apricot) travel together and fuse through the
            // Coral seam. Reserved to this screen + the Connected accent; nowhere else.
            BlendSeamView()
                .padding(.vertical, 2)

            Text("Compote lives in your menu bar — click the icon any time. Open the full window for messages, photos and files.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            // "here's what lives where" — menu bar vs main window.
            HStack(alignment: .top, spacing: 16) {
                whatLivesWhere(icon: "menubar.rectangle", title: "Menu bar",
                               body: "Connection, battery, send a file, clipboard.")
                whatLivesWhere(icon: "macwindow", title: "Main window",
                               body: "Messages, Photos, Files, Contacts.")
            }
            .padding(.top, 2)

            if showFileVaultNotice && fileVaultOff {
                FileVaultNoticeCard()   // M7 — non-blocking follow-on
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            Button {
                if fileVaultOff && !showFileVaultNotice {
                    showFileVaultNotice = true   // reveal M7 first; still never blocks
                } else {
                    onFinish()
                }
            } label: {
                Text("Finish")
                    .font(.headline)
                    .frame(minWidth: 180)
                    .padding(.vertical, 4)
            }
            .compoteGlassButton(prominent: true)
            .keyboardShortcut(.defaultAction)
        }
        .padding(36)
        .animation(.smooth(duration: 0.3), value: showFileVaultNotice)
    }

    private func whatLivesWhere(icon: String, title: String, body: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 30))
                .foregroundStyle(.tint)
            Text(title).font(.headline)
            Text(body)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 200)
        .padding(16)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(body)")
    }
}

// MARK: - M7 FileVault-off notice (informational, never blocks)

/// A standalone card so it can appear as the M6 follow-on and be rendered on its own for review.
struct FileVaultNoticeCard: View {
    var onOpenSettings: () -> Void = {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?FileVault") {
            NSWorkspace.shared.open(url)
        }
    }
    var onLater: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 6) {
                Text("Turn on FileVault for at-rest encryption")
                    .font(.callout.weight(.semibold))
                Text("Compote stores a copy of your messages, contacts and photo thumbnails on this Mac. For these to be encrypted at rest, turn on FileVault in System Settings. You can do this any time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    Button("Open FileVault settings", action: onOpenSettings)
                        .buttonStyle(.link)
                    Button("Later", action: onLater)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: 480, alignment: .leading)
        .background(.tint.opacity(0.10), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.tint.opacity(0.35)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Informational: turn on FileVault to encrypt cached data at rest. This does not block pairing.")
    }
}

// MARK: - MR-mismatch

private struct MismatchView: View {
    var onRetry: () -> Void
    var body: some View {
        RecoveryCard(
            symbol: "exclamationmark.triangle.fill", tint: Compote.Palette.warning,
            title: "The codes didn't match",
            message: "This can mean you're pairing with the wrong device — or, rarely, that someone else is on your network. If you're not sure, stop and try again in a place you trust.",
            primaryLabel: "Try again", primaryAction: onRetry)
    }
}

// MARK: - MR2 identity changed

private struct IdentityChangedView: View {
    let peer: String
    var onForgetAndPairAgain: () -> Void
    var onDismiss: () -> Void
    var body: some View {
        RecoveryCard(
            symbol: "person.crop.circle.badge.exclamationmark", tint: Compote.Palette.warning,
            title: "This device's identity has changed",
            message: "You paired with \(peer) before. This usually happens after the app is reinstalled or the phone was reset. Rarely, it can mean something is impersonating it.",
            primaryLabel: "Forget and pair again", primaryAction: onForgetAndPairAgain,
            secondaryLabel: "Not now", secondaryAction: onDismiss)
    }
}

// MARK: - generic transport/protocol failure

private struct FailureView: View {
    let reason: String
    var onRetry: () -> Void
    var body: some View {
        RecoveryCard(
            symbol: "wifi.exclamationmark", tint: Compote.Palette.warning,
            title: "Pairing didn't finish",
            message: reason,
            primaryLabel: "Try again", primaryAction: onRetry)
    }
}

/// Shared recovery/failure card layout (equal framing for MR-mismatch, MR2, failures).
private struct RecoveryCard: View {
    let symbol: String
    let tint: Color
    let title: String
    let message: String
    let primaryLabel: String
    let primaryAction: () -> Void
    var secondaryLabel: String? = nil
    var secondaryAction: () -> Void = {}

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: symbol)
                .font(.system(size: 46))
                .foregroundStyle(tint)
                .symbolRenderingMode(.hierarchical)
                .accessibilityHidden(true)
            Text(title)
                .font(.compoteDisplay(28))
                .multilineTextAlignment(.center)
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                if let secondaryLabel {
                    Button(secondaryLabel, action: secondaryAction)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                Button {
                    primaryAction()
                } label: {
                    Text(primaryLabel)
                        .font(.headline)
                        .frame(minWidth: 180)
                        .padding(.vertical, 4)
                }
                .compoteGlassButton(prominent: true)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(36)
        .accessibilityElement(children: .contain)
    }
}
