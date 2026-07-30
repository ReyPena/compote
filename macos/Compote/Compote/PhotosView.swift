import SwiftUI

/// The Connected screen's Photos section (PROTOCOL.md §8.8). Shown ONLY while the phone shares the
/// `photos` capability (gated by the caller). A neutral-glass card with a "Browse photos…" control
/// that presents the full gallery grid; opening it requests the first page. Purely a projection of
/// `AppState` + the injected `PhotoGalleryModel` — it never stores browsing truth.
struct PhotosPanel: View {
    let peerName: String
    /// Whether the live session can carry requests (only offer browsing while connected).
    let canBrowse: Bool
    /// Open the Photos gallery. Reuses `ConnectedView.openCapability` — the single open action shared
    /// with the "What your phone shares" row, so the card and that row present the SAME sheet.
    var onOpen: () -> Void = {}

    @Environment(\.compoteSnapshotMode) private var snapshotMode

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Photos").font(.headline)
            PluginEntryCard(
                icon: "photo.on.rectangle.angled",
                title: "Browse \(peerName)'s photos and videos",
                subtitle: canBrowse ? "Thumbnails load as you scroll · tap to download"
                                    : "Reconnect to browse photos",
                enabled: canBrowse,
                snapshotMode: snapshotMode,
                accessibilityAction: "Browse \(peerName)'s photos",
                action: onOpen
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The full gallery browser: a lazy, paged thumbnail grid (newest-first) with infinite scroll. For
/// each cell that scrolls into view it asks the model for a (batched, visible-only) thumbnail; nearing
/// the end triggers the next page via `next_cursor`. Tapping a cell requests the full-resolution
/// original (which arrives via the existing file-transfer receiver → ~/Downloads). Neutral-glass
/// styling consistent with the app. Thumbnails are held in memory only (never persisted).
struct PhotoGalleryView: View {
    let peerName: String
    var onClose: () -> Void = {}

    @Environment(PhotoGalleryModel.self) private var gallery
    @Environment(\.compoteSnapshotMode) private var snapshotMode

    private let columns = [GridItem(.adaptive(minimum: 108, maximum: 150), spacing: 10)]

    /// Denied ("Photos off on the phone") vs loading vs empty ("no photos") vs content — resolved once
    /// so the grid never shows the wrong reassurance (P1 item 9).
    private var contentState: PluginContentState {
        PluginContentState.resolve(enabled: gallery.enabled,
                                   loading: gallery.isLoadingPage,
                                   hasData: !gallery.items.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch contentState {
            case .denied:
                PluginDeniedState(icon: "photo.on.rectangle",
                                  title: "Photos are off on your phone",
                                  message: "Turn on Photos in Compote on \(peerName) to browse them here.")
            case .loading:
                PluginLoadingState(label: "Loading photos…")
            case .empty:
                PluginEmptyState(icon: "photo.on.rectangle",
                                 title: "No photos to show",
                                 message: "Photos and videos from \(peerName) will appear here.")
            case .content:
                if snapshotMode {
                    // `ScrollView` + `LazyVGrid` don't composite through the offscreen `ImageRenderer`
                    // (no viewport), so the snapshot path draws the grid directly; the live app scrolls.
                    sectionedGrid.padding(16)
                    loadingFooter
                    Spacer(minLength: 0)
                } else {
                    ScrollView {
                        sectionedGrid.padding(16)
                        loadingFooter
                    }
                }
            }
        }
        .background(Compote.Palette.pageBackground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The grid grouped into date sections ("Today" / "Yesterday" / "July 12") so a non-technical user
    /// can place a photo in time (P2 item 10), newest-first. Each section is one LazyVGrid.
    private var sectionedGrid: some View {
        LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
            ForEach(gallery.sections) { section in
                Section {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(section.items) { item in
                            PhotoCell(item: item, thumbnail: gallery.thumbnails[item.id],
                                      snapshotMode: snapshotMode,
                                      onOpen: { gallery.download(id: item.id) },
                                      onSave: { gallery.download(id: item.id) })
                                .onAppear {
                                    gallery.noteVisible(item.id)
                                    gallery.requestNextPageIfNeeded(reaching: item)
                                }
                        }
                    }
                } header: {
                    dateHeader(section.label)
                }
            }
        }
    }

    private func dateHeader(_ label: String) -> some View {
        Text(label)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .background(Compote.Palette.pageBackground.opacity(snapshotMode ? 0 : 0.85))
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var loadingFooter: some View {
        if gallery.isLoadingPage {
            ProgressView().controlSize(.small).padding(.bottom, 16)
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Photos").font(.title2.weight(.semibold))
                Text("From \(peerName)").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            closeButton
        }
        .padding(16)
    }

    @ViewBuilder private var closeButton: some View {
        if snapshotMode {
            Image(systemName: "xmark.circle.fill").font(.system(size: 22)).foregroundStyle(.secondary)
        } else {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 22)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close photos")
        }
    }

}

/// One gallery cell: the thumbnail plus a visible SAVE/download affordance (top-trailing, and
/// emphasized on hover) so downloading isn't a hidden "tap the picture" gesture (P2 item 10). Tapping
/// the thumbnail still downloads (the pre-existing path → ~/Downloads); the explicit button gives the
/// action a name for discoverability + VoiceOver. Extracted to its own view so each cell owns its
/// hover state. The offscreen snapshot draws the static styled cell (a real `.onHover`/`.plain` button
/// needs a hosting window) — the save glyph still reads as an affordance in stills.
private struct PhotoCell: View {
    let item: PhotoGridItem
    let thumbnail: NSImage?
    let snapshotMode: Bool
    let onOpen: () -> Void
    let onSave: () -> Void

    @State private var hovering = false

    var body: some View {
        let base = thumbnailContent
            .aspectRatio(1, contentMode: .fill)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.10)))
            .overlay(alignment: .bottomLeading) { if item.isVideo { videoBadge } }
            .overlay(alignment: .topTrailing) { saveAffordance }
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.isVideo ? "Video" : "Photo")
            .accessibilityHint("Downloads to your Mac")
            .accessibilityAddTraits(.isButton)

        if snapshotMode {
            base
        } else {
            base
                .onTapGesture { onOpen() }
                .onHover { hovering = $0 }
        }
    }

    /// The save/download control — always faintly present (discoverable), brighter on hover. In the
    /// live app it's a real button; in stills it's the static glyph.
    @ViewBuilder private var saveAffordance: some View {
        let prominent = hovering || snapshotMode
        let glyph = Image(systemName: "arrow.down.circle.fill")
            .font(.system(size: 20))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            .padding(6)
            .opacity(prominent ? 1 : 0.7)

        if snapshotMode {
            glyph
        } else {
            Button(action: onSave) { glyph }
                .buttonStyle(.plain)
                .accessibilityLabel(item.isVideo ? "Save video to your Mac" : "Save photo to your Mac")
        }
    }

    @ViewBuilder private var thumbnailContent: some View {
        if let thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .interpolation(.medium)
        } else {
            ZStack {
                Rectangle().fill(.quaternary.opacity(0.5))
                Image(systemName: item.isVideo ? "video" : "photo")
                    .font(.system(size: 22))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var videoBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "play.fill").font(.system(size: 9, weight: .bold))
            if let label = item.durationLabel, !label.isEmpty {
                Text(label).font(.caption2.weight(.semibold)).monospacedDigit()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(.black.opacity(0.55), in: .capsule)
        .padding(6)
    }
}
