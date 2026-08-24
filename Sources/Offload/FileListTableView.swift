import LibraryKit
import SwiftUI

/// Middle pane, "List" mode: a `Table` over the windowed `FileTableModel`.
/// Column headers marked with `value:` (Name, Size) drive `sortOrder`, which
/// is mapped back to a `FileSort` and re-fetched from scratch (never a
/// client-side sort of the partial, in-memory page).
///
/// Simplest-option note: `FileSort` also supports `.ext`/`.modDate`, but
/// those aren't part of the spec's column list, so no column surfaces them
/// here — wiring them up is one more `TableColumn` away if a later
/// milestone wants them. (Also keeps the column count low enough for the
/// `Table` result builder to type-check quickly.)
struct FileListTableView: View {
    let model: FileTableModel

    @Environment(AppModel.self) private var appModel
    @State private var selectedIds: Set<String> = []
    @State private var sortOrder = [KeyPathComparator(\FileRecord.fileName, order: .forward)]

    var body: some View {
        Table(model.files, selection: $selectedIds, sortOrder: $sortOrder) {
            nameColumn
            sizeColumn
            kindColumn
            codecColumn
            resolutionColumn
            durationColumn
            timecodeColumn
            hashColumn
            copiesColumn
        }
        .onChange(of: selectedIds) {
            appModel.selectedFileIds = selectedIds
            appModel.selectedFileRecords = model.files.filter { selectedIds.contains($0.id) }
        }
        .onChange(of: sortOrder) {
            guard let comparator = sortOrder.first, let sort = Formatting.fileSort(for: comparator) else { return }
            model.changeSort(sort)
        }
    }

    private var nameColumn: some TableColumnContent<FileRecord, KeyPathComparator<FileRecord>> {
        TableColumn("Name", value: \FileRecord.fileName) { (file: FileRecord) in
            Text(file.fileName)
                .foregroundStyle(Theme.textPrimary)
                .onAppear { model.loadMoreIfNeeded(currentItem: file) }
        }
    }

    private var sizeColumn: some TableColumnContent<FileRecord, KeyPathComparator<FileRecord>> {
        TableColumn("Size", value: \FileRecord.sizeBytes) { (file: FileRecord) -> Text in
            Text(ByteCountFormatter.string(fromByteCount: file.sizeBytes, countStyle: .file))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var kindColumn: some TableColumnContent<FileRecord, Never> {
        TableColumn("Kind") { (file: FileRecord) -> Text in
            Text(file.mediaKind.rawValue.capitalized)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var codecColumn: some TableColumnContent<FileRecord, Never> {
        TableColumn("Codec") { (file: FileRecord) -> Text in
            Text(file.codec ?? "—")
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var resolutionColumn: some TableColumnContent<FileRecord, Never> {
        TableColumn("Resolution") { (file: FileRecord) -> Text in
            Text(file.resolution ?? "—")
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var durationColumn: some TableColumnContent<FileRecord, Never> {
        TableColumn("Duration") { (file: FileRecord) -> Text in
            Text(Formatting.duration(file.durationSec))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var timecodeColumn: some TableColumnContent<FileRecord, Never> {
        TableColumn("TC") { (file: FileRecord) -> Text in
            Text(file.timecode ?? "—")
                .font(Theme.mono)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var hashColumn: some TableColumnContent<FileRecord, Never> {
        TableColumn("xxh64") { (file: FileRecord) in
            Text(Formatting.shortHash(file.xxh64))
                .font(Theme.mono)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var copiesColumn: some TableColumnContent<FileRecord, Never> {
        TableColumn("Copies") { (file: FileRecord) -> Text in
            Text("\(model.verifiedCounts[file.id] ?? 0)")
                .foregroundStyle(Theme.textSecondary)
        }
    }
}
