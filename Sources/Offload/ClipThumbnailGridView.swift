import AppKit
import LibraryKit
import SwiftUI

/// Middle pane, grouped Thumbnails mode's "Clips" section: one tile per
/// clip. Shows the clip's representative member's cached thumbnail (the
/// middle frame, for an image sequence — see `LibraryQueries.middleFrameFile`)
/// if one exists yet, else an icon by clip type; caption is the clip name
/// plus its frame count.
struct ClipThumbnailGridView: View {
    let model: ClipTableModel
    let queries: LibraryQueries?
    let thumbnailsURL: URL?
    let onSelectClip: (ClipRecord) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: Theme.s3)], spacing: Theme.s3) {
            ForEach(model.clips) { clip in
                ClipThumbnailCell(clip: clip, queries: queries, thumbnailsURL: thumbnailsURL)
                    .onTapGesture { onSelectClip(clip) }
                    .onAppear { model.loadMoreIfNeeded(currentItem: clip) }
            }
        }
    }
}

private struct ClipThumbnailCell: View {
    let clip: ClipRecord
    let queries: LibraryQueries?
    let thumbnailsURL: URL?

    @State private var representativeFileId: String?

    var body: some View {
        VStack(spacing: Theme.s2) {
            thumbnailImage
            VStack(spacing: 2) {
                Text(clip.name)
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(Formatting.clipTypeBadge(clip.clipType)) · \(clip.frameCount) frame\(clip.frameCount == 1 ? "" : "s")")
                    .font(Theme.mono)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(Theme.s2)
        .contentShape(Rectangle())
        .task(id: clip.id) { representativeFileId = try? queries?.middleFrameFile(clipId: clip.id)?.id }
    }

    /// V2-M10: same fill-width/fixed-10:7-aspect/rMed-corner treatment as
    /// `FileThumbnailGridView`'s cells — see that file's `thumbnailImage` doc
    /// for why the `GeometryReader` + outer `aspectRatio` pairing is needed.
    @ViewBuilder
    private var thumbnailImage: some View {
        GeometryReader { proxy in
            if let thumbnailsURL, let representativeFileId {
                let url = thumbnailsURL.appendingPathComponent("\(representativeFileId).heic")
                if FileManager.default.fileExists(atPath: url.path), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else {
                    icon
                }
            } else {
                icon
            }
        }
        .aspectRatio(10.0 / 7.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .background(Theme.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: Theme.rMed))
    }

    private var icon: some View {
        Image(systemName: Formatting.symbolName(for: clip.clipType))
            .font(.system(size: 32))
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
