import SwiftUI

// MARK: - The Blend Seam (design system §0, §5)
//
// The one signature: two fruit hues meet and merge into a warm coral seam —
// Mulberry ("your phone") on the left, Apricot ("your Mac") on the right, fusing
// through Coral where they cook together. It is RESERVED for the union moment
// (pairing success + the "Connected" accent) and is never a full-window wash.
//
// Motion: on appear the two marks travel toward center and the coral seam fuses
// in (~700 ms, one ease). With Reduce Motion the travel is dropped and the seam
// crossfades in statically — meaning is never gated on motion.

/// The pairing-success seam: two device marks fuse into the coral union band.
/// Restrained, localized, one orchestrated moment (§5).
struct BlendSeamView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.compoteSnapshotMode) private var snapshotMode
    /// Overall width of the seam element.
    var width: CGFloat = 240
    /// Height/thickness of the seam band.
    var thickness: CGFloat = 8
    /// Diameter of the two device marks at each end.
    var markSize: CGFloat = 16

    @State private var fused = false

    /// The static (fully-fused) presentation is used both for Reduce Motion and for
    /// the offscreen snapshot path (ImageRenderer never runs the appear animation).
    private var showStatic: Bool { reduceMotion || snapshotMode }

    private var seamGradient: LinearGradient {
        LinearGradient(
            colors: [Compote.Palette.mulberry, Compote.Palette.seam, Compote.Palette.apricot],
            startPoint: .leading, endPoint: .trailing)
    }

    var body: some View {
        ZStack {
            // The union band: mulberry → coral → apricot. It grows out from the
            // center as the two devices "cook together".
            Capsule()
                .fill(seamGradient)
                .frame(width: (fused || showStatic) ? width : 0, height: thickness)
                .opacity((fused || showStatic) ? 1 : 0)

            // The two device marks that slide toward the seam.
            HStack {
                Circle()
                    .fill(Compote.Palette.mulberry)
                    .frame(width: markSize, height: markSize)
                    .offset(x: (fused || showStatic) ? 0 : -width / 2)
                Spacer(minLength: 0)
                Circle()
                    .fill(Compote.Palette.apricot)
                    .frame(width: markSize, height: markSize)
                    .offset(x: (fused || showStatic) ? 0 : width / 2)
            }
            .frame(width: width)
        }
        .frame(width: width, height: max(thickness, markSize))
        .accessibilityHidden(true)
        .onAppear {
            if showStatic {
                fused = true
            } else {
                withAnimation(.smooth(duration: 0.75)) { fused = true }
            }
        }
    }
}

/// A thin coral seam underline for the "Connected" state (§0, §5) — the quiet,
/// persistent echo of the union moment. Static gradient; no motion.
struct ConnectedSeamAccent: View {
    var width: CGFloat = 120
    var thickness: CGFloat = 3

    var body: some View {
        Capsule()
            .fill(LinearGradient(
                colors: [Compote.Palette.mulberry, Compote.Palette.seam, Compote.Palette.apricot],
                startPoint: .leading, endPoint: .trailing))
            .frame(width: width, height: thickness)
            .accessibilityHidden(true)
    }
}
