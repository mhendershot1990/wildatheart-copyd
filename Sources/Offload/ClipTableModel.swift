import Foundation
import LibraryKit
import Observation

/// Windowed data source backing the middle pane's grouped List/Thumbnails
/// modes' "Clips" section. Same discipline as `FileTableModel`: never loads
/// a selection's clips in one shot — fetches 200 at a time via
/// `LibraryQueries.clipsPage` and appends more as the UI scrolls near the
/// end of what's loaded.
@MainActor
@Observable
final class ClipTableModel {
    private(set) var clips: [ClipRecord] = []
    private(set) var isLoadingMore = false
    private(set) var reachedEnd = false

    private var queries: LibraryQueries?
    private var assetIds: [String] = []
    private let pageSize = 200

    /// Points the model at a new selection (a folder's or asset's clip set)
    /// and reloads from scratch.
    func configure(queries: LibraryQueries?, assetIds: [String]) {
        self.queries = queries
        self.assetIds = assetIds
        reload()
    }

    func reload() {
        clips = []
        reachedEnd = false
        loadNextPage()
    }

    /// Call from a row/tile's `.onAppear`. Only actually fetches once the
    /// item is within the trailing ~20 of what's currently loaded.
    func loadMoreIfNeeded(currentItem: ClipRecord) {
        guard let index = clips.firstIndex(where: { $0.id == currentItem.id }) else { return }
        guard index >= clips.count - 20 else { return }
        loadNextPage()
    }

    private func loadNextPage() {
        guard !isLoadingMore, !reachedEnd, let queries else { return }
        guard !assetIds.isEmpty else {
            reachedEnd = true
            return
        }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let anchor = clips.last.map { ClipAnchor(record: $0) }
            let page = try queries.clipsPage(assetIds: assetIds, limit: pageSize, after: anchor)
            clips.append(contentsOf: page)
            if page.count < pageSize {
                reachedEnd = true
            }
        } catch {
            // Local sqlite reads aren't expected to fail; stop paging rather
            // than surface a per-row alert (mirrors `FileTableModel`).
            reachedEnd = true
        }
    }
}
