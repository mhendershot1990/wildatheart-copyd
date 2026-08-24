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

    /// V2-M10: the anchor for a shift-click range — the file id a plain or
    /// cmd-click most recently landed on. Range selection is computed against
    /// `model.files`' own order (the model's current item order), matching
    /// `FileListTableView`'s `Table` multi-select semantics.
    @State private var anchorFileId: String?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: Theme.s3)], spacing: Theme.s3) {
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
            .padding(Theme.s3)
        }
    }

    /// V2-M10 behavior fix: cmd-click toggles `file` in/out of the current
    /// selection; shift-click selects the contiguous range between the last
    /// anchor and `file` (ordered by `model.files`, not click order); a plain
    /// click replaces the selection with just `file` and becomes the new
    /// anchor — the same semantics `Table`'s built-in multi-select already
    /// gives `FileListTableView` for free.
    private func select(_ file: FileRecord) {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift), let anchorFileId,
           let anchorIndex = model.files.firstIndex(where: { $0.id == anchorFileId }),
           let targetIndex = model.files.firstIndex(where: { $0.id == file.id }) {
            let range = anchorIndex <= targetIndex ? anchorIndex...targetIndex : targetIndex...anchorIndex
            let selected = Array(model.files[range])
            appModel.selectedFileIds = Set(selected.map(\.id))
            appModel.selectedFileRecords = selected
        } else if modifiers.contains(.command) {
            var ids = appModel.selectedFileIds
            if ids.contains(file.id) {
                ids.remove(file.id)
            } else {
                ids.insert(file.id)
            }
            appModel.selectedFileIds = ids
            appModel.selectedFileRecords = model.files.filter { ids.contains($0.id) }
            anchorFileId = file.id
        } else {
            appModel.selectedFileIds = [file.id]
            appModel.selectedFileRecords = [file]
            anchorFileId = file.id
        }
    }
}

private struct ThumbnailCell: View {
    let file: FileRecord
    let thumbnailsURL: URL?
    let isSelected: Bool

    var body: some View {
        VStack(spacing: Theme.s2) {
            thumbnailImage
            Text(file.fileName)
                .font(Theme.meta)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(Theme.s2)
        .background(
            RoundedRectangle(cornerRadius: Theme.rMed)
                .fill(isSelected ? Theme.selection : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.rMed)
                .strokeBorder(isSelected ? Theme.accent : Color.clear, lineWidth: 2)
        )
        .contentShape(Rectangle())
    }

    /// V2-M10: fills the grid track's full width at a fixed 10:7 aspect
    /// (replacing the previous 140pt-pinned image sitting inside a
    /// 160pt-adaptive track) — a `GeometryReader` hands the image its exact
    /// box so it can `.scaledToFill()` + `.clipped()` into it, while the
    /// outer `aspectRatio`/`frame(maxWidth:)` pair is what actually claims
    /// the track's full width and derives the box's height from it.
    @ViewBuilder
    private var thumbnailImage: some View {
        GeometryReader { proxy in
            if let thumbnailsURL {
                let url = thumbnailsURL.appendingPathComponent("\(file.id).heic")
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
        Image(systemName: Formatting.symbolName(for: file.mediaKind))
            .font(.system(size: 32))
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
