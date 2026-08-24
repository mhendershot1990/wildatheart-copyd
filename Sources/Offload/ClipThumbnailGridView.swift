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
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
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
        VStack(spacing: 6) {
            thumbnailImage
                .frame(width: 140, height: 100)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.25)))
            VStack(spacing: 2) {
                Text(clip.name)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(Formatting.clipTypeBadge(clip.clipType)) · \(clip.frameCount) frame\(clip.frameCount == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .contentShape(Rectangle())
        .task(id: clip.id) { representativeFileId = try? queries?.middleFrameFile(clipId: clip.id)?.id }
    }

    @ViewBuilder
    private var thumbnailImage: some View {
        if let thumbnailsURL, let representativeFileId {
            let url = thumbnailsURL.appendingPathComponent("\(representativeFileId).heic")
            if FileManager.default.fileExists(atPath: url.path), let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                icon
            }
        } else {
            icon
        }
    }

    private var icon: some View {
        Image(systemName: Formatting.symbolName(for: clip.clipType))
            .font(.system(size: 32))
            .foregroundStyle(.secondary)
    }
}
