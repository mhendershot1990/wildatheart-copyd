import Foundation
import GRDB

// MARK: - Supporting types

/// A folder in the library tree, together with its subfolders and the
/// assets filed directly in it (assets are the tree's leaves).
public struct FolderNode: Sendable {
    public let folder: FolderRecord
    public let subfolders: [FolderNode]
    public let assets: [AssetRecord]

    public init(folder: FolderRecord, subfolders: [FolderNode], assets: [AssetRecord]) {
        self.folder = folder
        self.subfolders = subfolders
        self.assets = assets
    }
}

/// Sort orders supported by `LibraryQueries.filesPage`.
public enum FileSort: Sendable, Equatable {
    case name(ascending: Bool)
    case size(ascending: Bool)
    case ext(ascending: Bool)
    case modDate(ascending: Bool)

    /// The underlying `file` column this sort orders by.
    var column: String {
        switch self {
        case .name: return "fileName"
        case .size: return "sizeBytes"
        case .ext: return "ext"
        case .modDate: return "modDate"
        }
    }

    var ascending: Bool {
        switch self {
        case let .name(ascending), let .size(ascending), let .ext(ascending), let .modDate(ascending):
            return ascending
        }
    }
}

/// The last row seen on a page of `filesPage` results, used as the keyset
/// cursor for fetching the next page.
public struct FileAnchor: Sendable {
    public let key: DatabaseValue
    public let id: String

    public init(key: DatabaseValue, id: String) {
        self.key = key
        self.id = id
    }

    /// Builds the anchor from the last record of a page, given the sort that
    /// produced that page.
    public init(record: FileRecord, sort: FileSort) {
        self.id = record.id
        switch sort {
        case .name:
            self.key = record.fileName.databaseValue
        case .size:
            self.key = record.sizeBytes.databaseValue
        case .ext:
            self.key = record.ext.databaseValue
        case .modDate:
            self.key = record.modDate?.databaseValue ?? .null
        }
    }
}

/// Aggregate counts and totals over a selection of assets' files.
public struct SelectionAggregate: Sendable, Equatable {
    public var fileCount: Int
    public var totalBytes: Int64
    public var countsByMediaKind: [MediaKind: Int]
    public var hashedCount: Int
    public var verifiedFileCount: Int
    public var clipCount: Int

    public init(
        fileCount: Int,
        totalBytes: Int64,
        countsByMediaKind: [MediaKind: Int],
        hashedCount: Int,
        verifiedFileCount: Int,
        clipCount: Int = 0
    ) {
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.countsByMediaKind = countsByMediaKind
        self.hashedCount = hashedCount
        self.verifiedFileCount = verifiedFileCount
        self.clipCount = clipCount
    }

    static let zero = SelectionAggregate(
        fileCount: 0, totalBytes: 0, countsByMediaKind: [:], hashedCount: 0, verifiedFileCount: 0, clipCount: 0
    )
}

/// The last row seen on a page of `clipsPage` results, used as the keyset
/// cursor for fetching the next page. Simplest-correct cursor for V2-M1:
/// `(name, id)` — clips have no other natural ordering yet, and this mirrors
/// `FileAnchor`'s (column, id) tie-break shape.
public struct ClipAnchor: Sendable {
    public let name: String
    public let id: String

    public init(name: String, id: String) {
        self.name = name
        self.id = id
    }

    public init(record: ClipRecord) {
        self.name = record.name
        self.id = record.id
    }
}

/// A tri-state filter for `filesPage`'s optional `clip` membership: `.any`
/// (no filtering — default, unchanged behavior), `.equals(clipId)` (a single
/// clip's frames/parts, for the "drill into a clip" UI), or `.isNull` (loose
/// files not in any clip). Simplest-correct API for the milestone's "clipId
/// IS NULL" requirement, noted per the milestone spec.
public enum ClipFilter: Sendable, Equatable {
    case any
    case equals(String)
    case isNull
}

/// Job states that are not yet terminal.
private let activeJobStates: [String] = [
    JobState.scheduled.rawValue, JobState.running.rawValue, JobState.paused.rawValue, JobState.suspended.rawValue,
]

/// Job states that are terminal.
private let terminalJobStates: [String] = [
    JobState.cancelled.rawValue, JobState.failed.rawValue, JobState.completed.rawValue,
]

// MARK: - LibraryQueries

/// All reads and writes the app performs against a library bundle's database.
/// The UI never writes raw SQL directly — everything goes through here.
public struct LibraryQueries: Sendable {
    private let dbPool: DatabasePool

    public init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    // MARK: Folder tree

    /// The whole folder tree, rooted at the library's root folder. Assumes the
    /// tree is small enough to load in full.
    public func folderTree() throws -> FolderNode {
        try dbPool.read { db in try Self.fetchFolderTree(db) }
    }

    /// A `ValueObservation` that tracks the same fetch as `folderTree()`.
    public func observeFolderTree() -> ValueObservation<ValueReducers.Fetch<FolderNode>> {
        ValueObservation.tracking { db in try Self.fetchFolderTree(db) }
    }

    private static func fetchFolderTree(_ db: Database) throws -> FolderNode {
        let folders = try FolderRecord.fetchAll(db)
        let assets = try AssetRecord.fetchAll(db)
        guard let root = folders.first(where: { $0.id == LibraryBundle.rootFolderID }) else {
            throw LibraryError.notFound(id: LibraryBundle.rootFolderID)
        }
        return buildNode(for: root, allFolders: folders, allAssets: assets)
    }

    private static func buildNode(
        for folder: FolderRecord,
        allFolders: [FolderRecord],
        allAssets: [AssetRecord]
    ) -> FolderNode {
        let subfolders = allFolders
            .filter { $0.parentId == folder.id }
            .sorted { ($0.sortOrder, $0.name) < ($1.sortOrder, $1.name) }
            .map { buildNode(for: $0, allFolders: allFolders, allAssets: allAssets) }
        let ownAssets = allAssets
            .filter { $0.folderId == folder.id }
            .sorted { $0.name < $1.name }
        return FolderNode(folder: folder, subfolders: subfolders, assets: ownAssets)
    }

    // MARK: Folder CRUD

    public func createFolder(name: String, parentId: String) throws -> FolderRecord {
        try dbPool.write { db in
            let folder = FolderRecord(id: UUID().uuidString, parentId: parentId, name: name, sortOrder: 0)
            try folder.insert(db)
            return folder
        }
    }

    public func renameFolder(id: String, to name: String) throws {
        try dbPool.write { db in
            guard var folder = try FolderRecord.fetchOne(db, key: id) else {
                throw LibraryError.notFound(id: id)
            }
            folder.name = name
            try folder.update(db)
        }
    }

    /// Deletes a folder. Blocks (throws `.folderNotEmpty`) if it still
    /// contains subfolders or assets. The root folder can never be deleted.
    public func deleteFolder(id: String) throws {
        try dbPool.write { db in
            if id == LibraryBundle.rootFolderID {
                throw LibraryError.cannotDeleteRoot
            }
            guard let folder = try FolderRecord.fetchOne(db, key: id) else {
                throw LibraryError.notFound(id: id)
            }
            let childFolderCount = try FolderRecord.filter(Column("parentId") == id).fetchCount(db)
            let assetCount = try AssetRecord.filter(Column("folderId") == id).fetchCount(db)
            guard childFolderCount == 0, assetCount == 0 else {
                throw LibraryError.folderNotEmpty(id: id)
            }
            _ = try folder.delete(db)
        }
    }

    // MARK: Asset mutation

    public func moveAsset(id: String, toFolder folderId: String) throws {
        try dbPool.write { db in
            guard var asset = try AssetRecord.fetchOne(db, key: id) else {
                throw LibraryError.notFound(id: id)
            }
            asset.folderId = folderId
            try asset.update(db)
        }
    }

    public func renameAsset(id: String, to name: String) throws {
        try dbPool.write { db in
            guard var asset = try AssetRecord.fetchOne(db, key: id) else {
                throw LibraryError.notFound(id: id)
            }
            asset.name = name
            try asset.update(db)
        }
    }

    /// Deletes an asset; its files and file instances cascade via foreign keys.
    public func deleteAsset(id: String) throws {
        try dbPool.write { db in
            guard let asset = try AssetRecord.fetchOne(db, key: id) else {
                throw LibraryError.notFound(id: id)
            }
            _ = try asset.delete(db)
        }
    }

    // MARK: Folder subtree

    /// The ids of all assets filed anywhere within `folderId`'s subtree
    /// (including assets filed directly in `folderId` itself).
    public func assetIds(inFolderRecursive folderId: String) throws -> [String] {
        try dbPool.read { db in
            var folderIds = [folderId]
            var frontier = [folderId]
            while !frontier.isEmpty {
                let children = try FolderRecord
                    .filter(frontier.contains(Column("parentId")))
                    .select(Column("id"), as: String.self)
                    .fetchAll(db)
                if children.isEmpty { break }
                folderIds.append(contentsOf: children)
                frontier = children
            }
            return try AssetRecord
                .filter(folderIds.contains(Column("folderId")))
                .select(Column("id"), as: String.self)
                .fetchAll(db)
        }
    }

    // MARK: Files

    /// Keyset-paginated files across a set of assets. Never uses OFFSET and
    /// never loads all matching rows — pass the last row of the previous page
    /// (via `FileAnchor(record:sort:)`) to fetch the next page.
    public func filesPage(
        assetIds: [String],
        sort: FileSort,
        limit: Int,
        after anchor: FileAnchor?,
        clipFilter: ClipFilter = .any
    ) throws -> [FileRecord] {
        if assetIds.isEmpty { return [] }
        return try dbPool.read { db in
            var request = FileRecord.filter(assetIds.contains(Column("assetId")))
            switch clipFilter {
            case .any:
                break
            case let .equals(clipId):
                request = request.filter(Column("clipId") == clipId)
            case .isNull:
                request = request.filter(Column("clipId") == nil)
            }
            let column = sort.column
            if let anchor {
                let op = sort.ascending ? ">" : "<"
                request = request.filter(
                    sql: "(\(column) \(op) ? OR (\(column) = ? AND id \(op) ?))",
                    arguments: [anchor.key, anchor.key, anchor.id]
                )
            }
            let direction = sort.ascending ? "ASC" : "DESC"
            request = request
                .order(sql: "\(column) \(direction), id \(direction)")
                .limit(limit)
            return try request.fetchAll(db)
        }
    }

    public func fileCountAndBytes(assetIds: [String]) throws -> (count: Int, bytes: Int64) {
        if assetIds.isEmpty { return (0, 0) }
        return try dbPool.read { db in
            let request = FileRecord.filter(assetIds.contains(Column("assetId")))
            let count = try request.fetchCount(db)
            let bytes = try request.select(sum(Column("sizeBytes")), as: Int64?.self).fetchOne(db) ?? nil
            return (count, bytes ?? 0)
        }
    }

    /// Aggregate counts and totals over a selection of assets' files.
    public func aggregate(assetIds: [String]) throws -> SelectionAggregate {
        if assetIds.isEmpty { return .zero }
        return try dbPool.read { db in try Self.fetchAggregate(db, assetIds: assetIds) }
    }

    /// A `ValueObservation` that tracks the same fetch as `aggregate(assetIds:)`.
    public func observeAggregate(assetIds: [String]) -> ValueObservation<ValueReducers.Fetch<SelectionAggregate>> {
        ValueObservation.tracking { db in
            assetIds.isEmpty ? .zero : try Self.fetchAggregate(db, assetIds: assetIds)
        }
    }

    private static func fetchAggregate(_ db: Database, assetIds: [String]) throws -> SelectionAggregate {
        let base = FileRecord.filter(assetIds.contains(Column("assetId")))
        let fileCount = try base.fetchCount(db)
        let totalBytes = try base.select(sum(Column("sizeBytes")), as: Int64?.self).fetchOne(db) ?? nil
        let hashedCount = try base.filter(Column("xxh64") != nil).fetchCount(db)

        var countsByMediaKind: [MediaKind: Int] = [:]
        let placeholders = assetIds.map { _ in "?" }.joined(separator: ",")
        let groupRows = try Row.fetchAll(
            db,
            sql: "SELECT mediaKind, COUNT(*) AS n FROM file WHERE assetId IN (\(placeholders)) GROUP BY mediaKind",
            arguments: StatementArguments(assetIds)
        )
        for row in groupRows {
            let rawKind: String = row["mediaKind"]
            if let kind = MediaKind(rawValue: rawKind) {
                countsByMediaKind[kind] = row["n"]
            }
        }

        let verifiedFileCount = try Int.fetchOne(
            db,
            sql: """
            SELECT COUNT(DISTINCT file.id) FROM file
            JOIN fileInstance ON fileInstance.fileId = file.id AND fileInstance.status = ?
            WHERE file.assetId IN (\(placeholders))
            """,
            arguments: StatementArguments([FileInstanceStatus.verified.rawValue] + assetIds)
        ) ?? 0

        let clipCount = try ClipRecord.filter(assetIds.contains(Column("assetId"))).fetchCount(db)

        return SelectionAggregate(
            fileCount: fileCount,
            totalBytes: totalBytes ?? 0,
            countsByMediaKind: countsByMediaKind,
            hashedCount: hashedCount,
            verifiedFileCount: verifiedFileCount,
            clipCount: clipCount
        )
    }

    /// Verified-instance counts for a batch of files, keyed by file id. Files
    /// with zero verified instances are simply absent from the result (treat
    /// a missing key as 0).
    public func verifiedInstanceCounts(fileIds: [String]) throws -> [String: Int] {
        if fileIds.isEmpty { return [:] }
        return try dbPool.read { db in
            let placeholders = fileIds.map { _ in "?" }.joined(separator: ",")
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT fileId, COUNT(*) AS n FROM fileInstance
                WHERE fileId IN (\(placeholders)) AND status = ?
                GROUP BY fileId
                """,
                arguments: StatementArguments(fileIds + [FileInstanceStatus.verified.rawValue])
            )
            var result: [String: Int] = [:]
            for row in rows {
                let fileId: String = row["fileId"]
                result[fileId] = row["n"]
            }
            return result
        }
    }

    public func fileDetail(id: String) throws -> (file: FileRecord, instances: [FileInstanceRecord])? {
        try dbPool.read { db in
            guard let file = try FileRecord.fetchOne(db, key: id) else { return nil }
            let instances = try FileInstanceRecord.filter(Column("fileId") == id).fetchAll(db)
            return (file, instances)
        }
    }

    // MARK: Clips

    /// Keyset-paginated clips across a set of assets, ordered by `(name, id)`
    /// — never uses OFFSET and never loads all matching rows, same discipline
    /// as `filesPage`. Pass the last row of the previous page (via
    /// `ClipAnchor(record:)`) to fetch the next page.
    public func clipsPage(
        assetIds: [String],
        limit: Int,
        after anchor: ClipAnchor?
    ) throws -> [ClipRecord] {
        if assetIds.isEmpty { return [] }
        return try dbPool.read { db in
            var request = ClipRecord.filter(assetIds.contains(Column("assetId")))
            if let anchor {
                request = request.filter(
                    sql: "(name > ? OR (name = ? AND id > ?))",
                    arguments: [anchor.name, anchor.name, anchor.id]
                )
            }
            return try request
                .order(sql: "name ASC, id ASC")
                .limit(limit)
                .fetchAll(db)
        }
    }

    public func clipDetail(id: String) throws -> ClipRecord? {
        try dbPool.read { db in try ClipRecord.fetchOne(db, key: id) }
    }

    /// The single member file that's actually eligible for a thumbnail, for
    /// the grouped Thumbnails mode's "one tile per clip" tile. For an
    /// `.imageSequence`, `CopyEngine.createJob` leaves exactly one member
    /// (the middle frame) out of `unsupported`, so this lookup — filtered on
    /// the indexed `clipId` column plus a `thumbState` check — returns at
    /// most one row without ever touching the clip's other members; a
    /// 56k-frame ARRIRAW clip costs the same single indexed read as a
    /// 3-frame one. For a `.redClip`, every `.R3D` part is left `pending`
    /// like any other video file, so this simply returns one of them as a
    /// representative. `nil` if the clip currently has no such member.
    public func middleFrameFile(clipId: String) throws -> FileRecord? {
        try dbPool.read { db in
            try FileRecord
                .filter(Column("clipId") == clipId)
                .filter(Column("thumbState") != ThumbState.unsupported.rawValue)
                .fetchOne(db)
        }
    }

    // MARK: Copy jobs & tasks

    public func activeJobs() throws -> [CopyJobRecord] {
        try dbPool.read { db in try Self.fetchActiveJobs(db) }
    }

    /// A `ValueObservation` that tracks the same fetch as `activeJobs()`.
    public func observeActiveJobs() -> ValueObservation<ValueReducers.Fetch<[CopyJobRecord]>> {
        ValueObservation.tracking { db in try Self.fetchActiveJobs(db) }
    }

    private static func fetchActiveJobs(_ db: Database) throws -> [CopyJobRecord] {
        try CopyJobRecord
            .filter(activeJobStates.contains(Column("state")))
            .order(Column("createdAt"))
            .fetchAll(db)
    }

    public func jobHistory(limit: Int) throws -> [CopyJobRecord] {
        try dbPool.read { db in try Self.fetchJobHistory(db, limit: limit) }
    }

    /// A `ValueObservation` that tracks the same fetch as `jobHistory(limit:)`.
    /// Added for the Transfer view's live-updating history pane; reuses the
    /// exact fetch `jobHistory` already had, so no new fetch logic here.
    public func observeJobHistory(limit: Int) -> ValueObservation<ValueReducers.Fetch<[CopyJobRecord]>> {
        ValueObservation.tracking { db in try Self.fetchJobHistory(db, limit: limit) }
    }

    private static func fetchJobHistory(_ db: Database, limit: Int) throws -> [CopyJobRecord] {
        try CopyJobRecord
            .filter(terminalJobStates.contains(Column("state")))
            .order(Column("createdAt").desc)
            .limit(limit)
            .fetchAll(db)
    }

    /// A job's destination roots, in creation order. Used by the Transfer
    /// view's job-detail pane and by "Re-run" (to recreate the same fan-out).
    public func destinations(jobId: String) throws -> [CopyDestinationRecord] {
        try dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).order(Column("id")).fetchAll(db)
        }
    }

    /// Count of a job's tasks that have a recorded source hash (i.e. have at
    /// least started copying/verifying), for the Transfer view's hash-summary
    /// line ("N of M hashed").
    public func hashedTaskCount(jobId: String) throws -> Int {
        try dbPool.read { db in
            try CopyTaskRecord
                .filter(Column("jobId") == jobId)
                .filter(Column("sourceXXH64") != nil)
                .fetchCount(db)
        }
    }

    // MARK: Assets by id

    /// A single asset by id, or `nil` if it no longer exists. Used by
    /// "Re-run" to resolve a job's target folder from its `assetId`.
    public func asset(id: String) throws -> AssetRecord? {
        try dbPool.read { db in try AssetRecord.fetchOne(db, key: id) }
    }

    /// Keyset-paginated tasks for a job, optionally filtered by state.
    /// Pagination key is simply `id` (a UUID string) — the simplest cursor
    /// that is still stable, since tasks have no other natural ordering.
    public func tasksPage(
        jobId: String,
        state: TaskState?,
        limit: Int,
        after anchorId: String?
    ) throws -> [CopyTaskRecord] {
        try dbPool.read { db in
            var request = CopyTaskRecord.filter(Column("jobId") == jobId)
            if let state {
                request = request.filter(Column("state") == state.rawValue)
            }
            if let anchorId {
                request = request.filter(Column("id") > anchorId)
            }
            return try request.order(Column("id")).limit(limit).fetchAll(db)
        }
    }

    // MARK: V2-M6 — report data gathering support

    /// Every `fileHash` row for a batch of files, keyed `fileId -> (algo ->
    /// value)`. Used by `ReportDataSource` (asset-scope reports) instead of a
    /// raw SQL join — always called with a bounded batch of file ids (never
    /// the whole asset at once), same discipline as `verifiedInstanceCounts`.
    public func fileHashes(fileIds: [String]) throws -> [String: [String: String]] {
        if fileIds.isEmpty { return [:] }
        return try dbPool.read { db in
            let rows = try FileHashRecord.filter(fileIds.contains(Column("fileId"))).fetchAll(db)
            var result: [String: [String: String]] = [:]
            for row in rows {
                result[row.fileId, default: [:]][row.algo] = row.value
            }
            return result
        }
    }

    /// A batch of `clip` rows by id, for resolving a batch of files'
    /// `clipId` -> clip name lookups (report generation's file table).
    public func clips(ids: [String]) throws -> [ClipRecord] {
        if ids.isEmpty { return [] }
        return try dbPool.read { db in try ClipRecord.filter(ids.contains(Column("id"))).fetchAll(db) }
    }

    /// A batch of `file` rows by id — used by job-scope report generation to
    /// resolve a batch of `copyTask.fileId`s to their `clipId`/`mediaKind`
    /// (for the contact sheet's clip-grouping) without a raw join.
    public func filesByIds(_ ids: [String]) throws -> [FileRecord] {
        if ids.isEmpty { return [] }
        return try dbPool.read { db in try FileRecord.filter(ids.contains(Column("id"))).fetchAll(db) }
    }

    /// Every `copyTaskDestination` row for a batch of tasks, keyed `taskId ->
    /// (destinationId -> state)`. Used by job-scope report generation for the
    /// per-destination "verified?" columns, always called with a bounded
    /// batch of task ids.
    public func taskDestinationStates(taskIds: [String]) throws -> [String: [String: TaskDestinationState]] {
        if taskIds.isEmpty { return [:] }
        return try dbPool.read { db in
            let rows = try CopyTaskDestinationRecord.filter(taskIds.contains(Column("taskId"))).fetchAll(db)
            var result: [String: [String: TaskDestinationState]] = [:]
            for row in rows {
                result[row.taskId, default: [:]][row.destinationId] = row.state
            }
            return result
        }
    }

    // MARK: V2-M7 — card-insert offer

    /// Whether any registered `asset` came from a source volume whose UUID
    /// is `originVolumeUUID` — used by `VolumeMonitor`'s camera-card-insert
    /// offer to avoid re-prompting for a card that's already been
    /// offloaded/indexed into this library. Volume-UUID-keyed (rather than a
    /// bare path comparison) so it still recognizes the card correctly even
    /// if it's since been remounted at a different path.
    public func assetExists(originVolumeUUID: String) throws -> Bool {
        try dbPool.read { db in
            try AssetRecord.filter(Column("originVolumeUUID") == originVolumeUUID).fetchCount(db) > 0
        }
    }

    // MARK: V2-M7 — offload presets

    /// Every saved preset, alphabetical by name — the simplest stable order
    /// for a picker with no other natural ordering.
    public func presets() throws -> [PresetRecord] {
        try dbPool.read { db in try PresetRecord.order(Column("name")).fetchAll(db) }
    }

    /// Inserts a new preset. `name` is UNIQUE at the schema level, so saving
    /// a second preset under an already-used name throws (a `DatabaseError`)
    /// rather than silently overwriting the existing one — simplest correct
    /// choice, per the milestone: the UI surfaces that as an ordinary error
    /// rather than this layer deciding to upsert-by-name on its behalf.
    public func savePreset(_ preset: PresetRecord) throws {
        try dbPool.write { db in try preset.insert(db) }
    }

    public func deletePreset(id: String) throws {
        try dbPool.write { db in _ = try PresetRecord.deleteOne(db, key: id) }
    }
}
