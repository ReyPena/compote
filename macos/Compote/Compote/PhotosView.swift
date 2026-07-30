import SwiftUI

/// The Connected screen's Photos section (PROTOCOL.md §8.8). Shown ONLY while the phone shares the
/// `photos` capability (gated by the caller). A neutral-glass card with a "Browse photos…" control
/// that presents the full gallery grid; opening it requests the first page. Purely a projection of
/// `AppState` + the injected `PhotoGalleryModel` — it never stores browsing truth.
struct PhotosPanel: View {
    let peerName: String
    /// Whether the live session can carry requests (only offer browsing while connected).
    let canBrowse: Bool

    @Environment(PhotoGalleryModel.self) private var gallery
    @Environment(\.compoteSnapshotMode) private var snapshotMode
    @State private var showingGallery = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Photos").font(.headline)
            HStack(spacing: 12) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 22))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Browse \(peerName)'s photos and videos")
                        .font(.body.weight(.medium))
                    Text(canBrowse ? "Thumbnails load as you scroll · tap to download"
                                   : "Reconnect to browse photos")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                browseButton
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showingGallery, onDismiss: {}) {
            PhotoGalleryView(peerName: peerName, onClose: { showingGallery = false })
                .environment(gallery)
                .frame(minWidth: 640, minHeight: 560)
        }
    }

    @ViewBuilder private var browseButton: some View {
        // `.buttonStyle` needs a hosting window; the offscreen snapshot path draws a styled label.
        if snapshotMode {
            browseLabel
        } else {
            Button {
                gallery.requestFirstPage()   // open → request the first page (newest-first)
                showingGallery = true
            } label: { browseLabel }
                .buttonStyle(.plain)
                .disabled(!canBrowse)
                .accessibilityLabel("Browse \(peerName)'s photos")
        }
    }

    private var browseLabel: some View {
        Text("Browse photos…")
            .font(.caption.weight(.semibold))
            .foregroundStyle(canBrowse ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background((canBrowse ? Color.accentColor : .gray).opacity(0.12), in: .capsule)
            .overlay(Capsule().strokeBorder((canBrowse ? Color.accentColor : .gray).opacity(0.30)))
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

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // `ScrollView` + `LazyVGrid` don't composite through the offscreen `ImageRenderer` (no
            // viewport), so the snapshot path draws the grid directly; the live app scrolls lazily.
            if snapshotMode {
                grid.padding(16)
                loadingFooter
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    grid.padding(16)
                    loadingFooter
                }
            }
        }
        .background(Compote.Palette.pageBackground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(gallery.items) { item in
                cell(item)
                    .onAppear {
                        gallery.noteVisible(item.id)
                        gallery.requestNextPageIfNeeded(reaching: item)
                    }
            }
        }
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

    @ViewBuilder private func cell(_ item: PhotoGridItem) -> some View {
        let content = thumbnailContent(item)
            .aspectRatio(1, contentMode: .fill)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.10)))
            .overlay(alignment: .bottomLeading) { if item.isVideo { videoBadge(item) } }
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityLabel(item.isVideo ? "Video, tap to download" : "Photo, tap to download")

        if snapshotMode {
            content
        } else {
            content.onTapGesture { gallery.download(id: item.id) }
        }
    }

    @ViewBuilder private func thumbnailContent(_ item: PhotoGridItem) -> some View {
        if let image = gallery.thumbnails[item.id] {
            Image(nsImage: image)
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

    private func videoBadge(_ item: PhotoGridItem) -> some View {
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
