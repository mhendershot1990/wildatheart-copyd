import AppKit
import LibraryKit
import SwiftUI

/// Middle pane, "Thumbnails" mode: a `LazyVGrid` over the same windowed
/// `FileTableModel` used by the List mode. Real thumbnails (M8) will land at
/// `bundle.thumbnailsURL/<fileId>.heic`; until then (or if a given file has
/// none yet) an SF Symbol icon by media kind stands in — so no UI change is
/// needed once M8 starts writing those files.
struct FileThumbnailGridView: View {
    let model: FileTableModel
    let thumbnailsURL: URL?

    @Environment(AppModel.self) private var appModel

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                ForEach(model.files) { file in
                    ThumbnailCell(
                        file: file,
                        thumbnailsURL: thumbnailsURL,
                        isSelected: appModel.selectedFileIds.contains(file.id)
                    )
                    .onTapGesture { select(file) }
                    .onAppear { model.loadMoreIfNeeded(currentItem: file) }
                }
            }
            .padding(12)
        }
    }

    private func select(_ file: FileRecord) {
        appModel.selectedFileIds = [file.id]
        appModel.selectedFileRecords = [file]
    }
}

private struct ThumbnailCell: View {
    let file: FileRecord
    let thumbnailsURL: URL?
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 6) {
            thumbnailImage
                .frame(width: 140, height: 100)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.25)))
            Text(file.fileName)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(8)
        .background(
            isSelected ? Color.accentColor.opacity(0.18) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var thumbnailImage: some View {
        if let thumbnailsURL {
            let url = thumbnailsURL.appendingPathComponent("\(file.id).heic")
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
        Image(systemName: Formatting.symbolName(for: file.mediaKind))
            .font(.system(size: 32))
            .foregroundStyle(.secondary)
    }
}
