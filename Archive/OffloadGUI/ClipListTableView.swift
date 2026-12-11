import LibraryKit
import SwiftUI

/// Middle pane, grouped List mode's "Clips" table: one row per clip (name,
/// type badge "SEQ"/"RED", frame count, frame range, total size). Selecting
/// a row drills into that clip's frames/parts via `onSelectClip`.
struct ClipListTableView: View {
    let model: ClipTableModel
    let onSelectClip: (ClipRecord) -> Void

    @State private var selectedIds: Set<String> = []

    var body: some View {
        Table(model.clips, selection: $selectedIds) {
            nameColumn
            typeColumn
            framesColumn
            rangeColumn
            sizeColumn
        }
        .onChange(of: selectedIds) {
            guard let id = selectedIds.first, let clip = model.clips.first(where: { $0.id == id }) else { return }
            onSelectClip(clip)
        }
    }

    private var nameColumn: some TableColumnContent<ClipRecord, Never> {
        TableColumn("Name") { (clip: ClipRecord) in
            Text(clip.name)
                .foregroundStyle(Theme.textPrimary)
                .onAppear { model.loadMoreIfNeeded(currentItem: clip) }
        }
    }

    private var typeColumn: some TableColumnContent<ClipRecord, Never> {
        TableColumn("Type") { (clip: ClipRecord) -> Text in
            Text(Formatting.clipTypeBadge(clip.clipType))
                .font(Theme.mono)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var framesColumn: some TableColumnContent<ClipRecord, Never> {
        TableColumn("Frames") { (clip: ClipRecord) -> Text in
            Text("\(clip.frameCount)")
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var rangeColumn: some TableColumnContent<ClipRecord, Never> {
        TableColumn("Range") { (clip: ClipRecord) -> Text in
            Text(Formatting.frameRange(clip))
                .font(Theme.mono)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var sizeColumn: some TableColumnContent<ClipRecord, Never> {
        TableColumn("Size") { (clip: ClipRecord) -> Text in
            Text(ByteCountFormatter.string(fromByteCount: clip.totalBytes, countStyle: .file))
                .foregroundStyle(Theme.textSecondary)
        }
    }
}
