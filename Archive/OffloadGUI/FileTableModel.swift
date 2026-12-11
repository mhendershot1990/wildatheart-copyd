import Foundation
import LibraryKit
import Observation

/// Windowed data source backing both the List (Table) and Thumbnails modes
/// of the middle pane. Never loads a selection's files in one shot: it
/// fetches 200 at a time via `LibraryQueries.filesPage` and appends more as
/// the UI scrolls near the end of what's loaded.
@MainActor
@Observable
final class FileTableModel {
    private(set) var files: [FileRecord] = []
    private(set) var verifiedCounts: [String: Int] = [:]
    private(set) var isLoadingMore = false
    private(set) var reachedEnd = false

    private(set) var sort: FileSort = .name(ascending: true)

    private var queries: LibraryQueries?
    private var assetIds: [String] = []
    private var clipFilter: ClipFilter = .any
    private let pageSize = 200

    /// Points the model at a new selection (a folder's or asset's file set)
    /// and reloads from scratch. `clipFilter` defaults to `.any` (unchanged
    /// v1 behavior); V2-M1's grouped middle-pane modes pass `.equals(clipId)`
    /// for a clip's frame/part drill-in, or `.isNull` for the loose-files
    /// section.
    func configure(queries: LibraryQueries?, assetIds: [String], clipFilter: ClipFilter = .any) {
        self.queries = queries
        self.assetIds = assetIds
        self.clipFilter = clipFilter
        reload()
    }

    /// Re-fetches from scratch under a new sort. Called when a Table column
    /// header changes the sort order.
    func changeSort(_ newSort: FileSort) {
        guard newSort != sort else { return }
        sort = newSort
        reload()
    }

    func reload() {
        files = []
        verifiedCounts = [:]
        reachedEnd = false
        loadNextPage(reset: true)
    }

    /// Call from a row's `.onAppear`. Only actually fetches once the row is
    /// within the trailing ~20 of what's currently loaded.
    func loadMoreIfNeeded(currentItem: FileRecord) {
        guard let index = files.firstIndex(where: { $0.id == currentItem.id }) else { return }
        guard index >= files.count - 20 else { return }
        loadNextPage(reset: false)
    }

    private func loadNextPage(reset: Bool) {
        guard !isLoadingMore, !reachedEnd, let queries else { return }
        guard !assetIds.isEmpty else {
            reachedEnd = true
            return
        }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let anchor: FileAnchor? = reset ? nil : files.last.map { FileAnchor(record: $0, sort: sort) }
            let page = try queries.filesPage(
                assetIds: assetIds, sort: sort, limit: pageSize, after: anchor, clipFilter: clipFilter
            )
            files.append(contentsOf: page)
            if page.count < pageSize {
                reachedEnd = true
            }
            let newCounts = try queries.verifiedInstanceCounts(fileIds: page.map(\.id))
            verifiedCounts.merge(newCounts) { _, new in new }
        } catch {
            // Local sqlite reads aren't expected to fail; stop paging rather
            // than surface a per-row alert.
            reachedEnd = true
        }
    }
}
