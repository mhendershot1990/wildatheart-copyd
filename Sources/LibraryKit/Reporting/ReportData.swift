import Foundation
import GRDB

// MARK: - Row / cell types shared by the PDF/CSV/ALE builders

/// One report row, general enough to serve both scopes:
/// - job scope: one row per `copyTask` (a source file this job touched).
///   `mediaKind`/`clipName`/`codec`/`resolution`/`durationSec`/`timecode` are
///   always `nil` (`copyTask` doesn't carry them) and `perDestinationVerified`
///   is populated.
/// - asset scope: one row per `file`. `perDestinationVerified` is always
///   `nil` (no per-destination breakdown makes sense outside a job); `hashes`
///   comes from the `fileHash` table instead of `copyTask.extraHashes`.
public struct ReportFileRow: Sendable {
    public var relativePath: String
    public var fileName: String
    public var sizeBytes: Int64
    public var mediaKind: String?
    public var clipName: String?
    public var codec: String?
    public var resolution: String?
    public var durationSec: Double?
    public var timecode: String?
    /// Algorithm raw value (`"xxh64"`, `"md5"`, `"xxh3_64"`, `"sha1"`,
    /// `"sha256"`, `"c4"`) -> hex/id string. Always includes `"xxh64"` when
    /// known, for both scopes.
    public var hashes: [String: String]
    /// Number of destinations (job scope) or `fileInstance` rows (asset
    /// scope) verified for this row.
    public var verifiedCopies: Int
    /// Job scope only: destination id -> verified. `nil` for asset-scope rows.
    public var perDestinationVerified: [String: Bool]?

    public init(
        relativePath: String,
        fileName: String,
        sizeBytes: Int64,
        mediaKind: String? = nil,
        clipName: String? = nil,
        codec: String? = nil,
        resolution: String? = nil,
        durationSec: Double? = nil,
        timecode: String? = nil,
        hashes: [String: String] = [:],
        verifiedCopies: Int = 0,
        perDestinationVerified: [String: Bool]? = nil
    ) {
        self.relativePath = relativePath
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.mediaKind = mediaKind
        self.clipName = clipName
        self.codec = codec
        self.resolution = resolution
        self.durationSec = durationSec
        self.timecode = timecode
        self.hashes = hashes
        self.verifiedCopies = verifiedCopies
        self.perDestinationVerified = perDestinationVerified
    }
}

/// One destination of a job report, plus the ASC-MHL generation filenames
/// found under its `ascmhl/` folder (filesystem scan, done once up front —
/// per the milestone's "filesystem, ok" note).
public struct JobReportDestination: Sendable {
    public let id: String
    public let rootPath: String
    public let status: DestinationStatus
    public let mhlGenerationFilenames: [String]

    public init(id: String, rootPath: String, status: DestinationStatus, mhlGenerationFilenames: [String]) {
        self.id = id
        self.rootPath = rootPath
        self.status = status
        self.mhlGenerationFilenames = mhlGenerationFilenames
    }
}

/// Everything a job-scope report's summary page needs, gathered up front
/// (small/bounded data only — the per-task file-table rows are streamed
/// separately via `ReportDataSource.forEachJobFileRow`).
public struct JobReportData: Sendable {
    public let job: CopyJobRecord
    public let destinations: [JobReportDestination]
    public let asset: AssetRecord?
    /// Parsed from `job.hashAlgos`' CSV — plain strings, since the
    /// `HashAlgorithm` enum lives in `CopyEngineKit` and `LibraryKit` cannot
    /// depend on it (the dependency runs the other way).
    public let hashAlgos: [String]
    public let errorTasks: [CopyTaskRecord]
    /// `true` if this job has more failed tasks than `errorTasks` holds —
    /// the error list is capped (same discipline `JobDetailPane`'s own error
    /// section already uses) rather than materialized without bound.
    public let errorTasksTruncated: Bool

    public init(
        job: CopyJobRecord,
        destinations: [JobReportDestination],
        asset: AssetRecord?,
        hashAlgos: [String],
        errorTasks: [CopyTaskRecord],
        errorTasksTruncated: Bool
    ) {
        self.job = job
        self.destinations = destinations
        self.asset = asset
        self.hashAlgos = hashAlgos
        self.errorTasks = errorTasks
        self.errorTasksTruncated = errorTasksTruncated
    }
}

/// Everything an asset-scope report's summary page needs. File/clip rows are
/// streamed separately via `ReportDataSource.forEachAssetFileRow`/
/// `forEachAssetClip`.
public struct AssetReportData: Sendable {
    public let asset: AssetRecord
    public let aggregate: SelectionAggregate

    public init(asset: AssetRecord, aggregate: SelectionAggregate) {
        self.asset = asset
        self.aggregate = aggregate
    }
}

/// One cell of an optional PDF contact sheet: a clip (one cell regardless of
/// frame count) or a loose video/image file. `thumbnailFileId` is the `file`
/// row whose `<fileId>.heic` the renderer should look up in the thumbnails
/// cache; `nil` means "no eligible member found — draw a placeholder."
public struct ContactSheetCell: Sendable {
    public let caption: String
    public let thumbnailFileId: String?

    public init(caption: String, thumbnailFileId: String?) {
        self.caption = caption
        self.thumbnailFileId = thumbnailFileId
    }
}

// MARK: - ReportDataSource

/// Gathers report data for the PDF/CSV/ALE builders, entirely read-only over
/// existing tables (no schema change — V2-M6 needed none). Every method that
/// could touch an unbounded number of rows (an asset can have 56k files)
/// either streams via a `forEach...` closure in fixed-size keyset batches, or
/// caps the amount of data materialized (contact-sheet cells, the error-task
/// list) — see each method's doc. Delegates every actual fetch to
/// `LibraryQueries` rather than issuing raw SQL itself, same "UI/callers
/// never write raw SQL" discipline the rest of the app follows.
public struct ReportDataSource: Sendable {
    private let dbPool: DatabasePool
    private let queries: LibraryQueries

    public init(dbPool: DatabasePool) {
        self.dbPool = dbPool
        self.queries = LibraryQueries(dbPool: dbPool)
    }

    // MARK: Job report

    public func jobReport(jobId: String) throws -> JobReportData {
        guard let job = try dbPool.read({ db in try CopyJobRecord.fetchOne(db, key: jobId) }) else {
            throw LibraryError.notFound(id: jobId)
        }
        let rawDestinations = try queries.destinations(jobId: jobId)
        let destinations = rawDestinations.map { dest in
            JobReportDestination(
                id: dest.id,
                rootPath: dest.rootPath,
                status: dest.status,
                mhlGenerationFilenames: Self.mhlGenerationFilenames(destinationRoot: dest.rootPath)
            )
        }
        let asset = try job.assetId.flatMap { try queries.asset(id: $0) }
        let hashAlgos = job.hashAlgos.split(separator: ",").map(String.init)

        // Bounded error list: fetch one more than the cap so we can tell
        // whether there are more failures than we're willing to materialize,
        // without ever loading every failed task unbounded.
        let errorCap = 200
        let errorPage = try queries.tasksPage(jobId: jobId, state: .failed, limit: errorCap + 1, after: nil)
        let truncated = errorPage.count > errorCap
        let errorTasks = truncated ? Array(errorPage.prefix(errorCap)) : errorPage

        return JobReportData(
            job: job,
            destinations: destinations,
            asset: asset,
            hashAlgos: hashAlgos,
            errorTasks: errorTasks,
            errorTasksTruncated: truncated
        )
    }

    /// Streams every `copyTask` for `jobId` as `ReportFileRow`s, `batchSize`
    /// at a time (never all at once), with each batch's hashes decoded from
    /// `sourceXXH64`/`extraHashes` and per-destination verified state filled
    /// in from `taskDestinationStates`.
    public func forEachJobFileRow(
        jobId: String,
        batchSize: Int = 500,
        _ body: ([ReportFileRow]) throws -> Void
    ) throws {
        let destinations = try queries.destinations(jobId: jobId)
        var anchor: String?
        while true {
            let tasks = try queries.tasksPage(jobId: jobId, state: nil, limit: batchSize, after: anchor)
            if tasks.isEmpty { break }

            let destStates = try queries.taskDestinationStates(taskIds: tasks.map(\.id))
            let rows = tasks.map { task -> ReportFileRow in
                var hashes = Self.decodeExtraHashes(task.extraHashes)
                if let sourceXXH64 = task.sourceXXH64 {
                    hashes["xxh64"] = sourceXXH64
                }
                var perDestination: [String: Bool] = [:]
                var verifiedCount = 0
                let states = destStates[task.id] ?? [:]
                for dest in destinations {
                    let verified = states[dest.id] == .verified
                    perDestination[dest.id] = verified
                    if verified { verifiedCount += 1 }
                }
                return ReportFileRow(
                    relativePath: task.relativePath,
                    fileName: (task.relativePath as NSString).lastPathComponent,
                    sizeBytes: task.sizeBytes,
                    hashes: hashes,
                    verifiedCopies: verifiedCount,
                    perDestinationVerified: perDestination
                )
            }
            try body(rows)

            anchor = tasks.last?.id
            if tasks.count < batchSize { break }
        }
    }

    /// Bounded (`cap`+1 rows materialized at most) contact-sheet cells for a
    /// job report: one cell per distinct clip its tasks' files belong to,
    /// plus one cell per loose video/image file, in the order encountered.
    /// `truncated` is `true` when more cells exist beyond `cap`.
    public func jobContactSheetCells(jobId: String, cap: Int) throws -> (cells: [ContactSheetCell], truncated: Bool) {
        var cells: [ContactSheetCell] = []
        var seenClipIds: Set<String> = []
        let probeLimit = cap + 1

        var anchor: String?
        outer: while cells.count < probeLimit {
            let tasks = try queries.tasksPage(jobId: jobId, state: nil, limit: 200, after: anchor)
            if tasks.isEmpty { break }

            let fileIds = tasks.compactMap(\.fileId)
            let filesById = Dictionary(uniqueKeysWithValues: try queries.filesByIds(fileIds).map { ($0.id, $0) })

            for task in tasks {
                guard let fileId = task.fileId, let file = filesById[fileId] else { continue }
                if let clipId = file.clipId {
                    guard !seenClipIds.contains(clipId) else { continue }
                    seenClipIds.insert(clipId)
                    guard let clip = try queries.clipDetail(id: clipId) else { continue }
                    let thumbFile = try queries.middleFrameFile(clipId: clipId)
                    cells.append(
                        ContactSheetCell(caption: "\(clip.name) (\(clip.frameCount) frames)", thumbnailFileId: thumbFile?.id)
                    )
                } else if file.mediaKind == .video || file.mediaKind == .image {
                    cells.append(ContactSheetCell(caption: file.fileName, thumbnailFileId: file.id))
                }
                if cells.count >= probeLimit { break outer }
            }

            anchor = tasks.last?.id
            if tasks.count < 200 { break }
        }

        return Self.capCells(cells, cap: cap)
    }

    // MARK: Asset report

    public func assetReport(assetId: String) throws -> AssetReportData {
        guard let asset = try queries.asset(id: assetId) else {
            throw LibraryError.notFound(id: assetId)
        }
        let aggregate = try queries.aggregate(assetIds: [assetId])
        return AssetReportData(asset: asset, aggregate: aggregate)
    }

    /// Streams every `file` row of `assetId` as `ReportFileRow`s, `batchSize`
    /// at a time, with each batch's `fileHash` values, verified-instance
    /// counts, and clip-name lookups fetched as a single batched query each
    /// (never per-row).
    public func forEachAssetFileRow(
        assetId: String,
        batchSize: Int = 500,
        _ body: ([ReportFileRow]) throws -> Void
    ) throws {
        var anchor: FileAnchor?
        let sort = FileSort.name(ascending: true)
        while true {
            let files = try queries.filesPage(assetIds: [assetId], sort: sort, limit: batchSize, after: anchor)
            if files.isEmpty { break }

            let fileIds = files.map(\.id)
            let hashesByFile = try queries.fileHashes(fileIds: fileIds)
            let verifiedCounts = try queries.verifiedInstanceCounts(fileIds: fileIds)
            let clipIds = Array(Set(files.compactMap(\.clipId)))
            let clipNameById = Dictionary(uniqueKeysWithValues: try queries.clips(ids: clipIds).map { ($0.id, $0.name) })

            let rows = files.map { file -> ReportFileRow in
                var hashes = hashesByFile[file.id] ?? [:]
                if let xxh64 = file.xxh64 {
                    hashes["xxh64"] = xxh64
                }
                return ReportFileRow(
                    relativePath: file.relativePath,
                    fileName: file.fileName,
                    sizeBytes: file.sizeBytes,
                    mediaKind: file.mediaKind.rawValue,
                    clipName: file.clipId.flatMap { clipNameById[$0] },
                    codec: file.codec,
                    resolution: file.resolution,
                    durationSec: file.durationSec,
                    timecode: file.timecode,
                    hashes: hashes,
                    verifiedCopies: verifiedCounts[file.id] ?? 0
                )
            }
            try body(rows)

            anchor = FileAnchor(record: files.last!, sort: sort)
            if files.count < batchSize { break }
        }
    }

    /// Streams every `clip` row of `assetId`, `batchSize` at a time — used by
    /// the asset report's clip-summary section.
    public func forEachAssetClip(
        assetId: String,
        batchSize: Int = 500,
        _ body: ([ClipRecord]) throws -> Void
    ) throws {
        var anchor: ClipAnchor?
        while true {
            let batch = try queries.clipsPage(assetIds: [assetId], limit: batchSize, after: anchor)
            if batch.isEmpty { break }
            try body(batch)
            anchor = ClipAnchor(record: batch.last!)
            if batch.count < batchSize { break }
        }
    }

    /// Bounded (`cap`+1 rows materialized at most) contact-sheet cells for an
    /// asset report: one cell per clip, then one cell per loose video/image
    /// file. `truncated` is `true` when more cells exist beyond `cap`.
    public func assetContactSheetCells(assetId: String, cap: Int) throws -> (cells: [ContactSheetCell], truncated: Bool) {
        var cells: [ContactSheetCell] = []
        let probeLimit = cap + 1

        var clipAnchor: ClipAnchor?
        clipLoop: while cells.count < probeLimit {
            let batch = try queries.clipsPage(assetIds: [assetId], limit: 100, after: clipAnchor)
            if batch.isEmpty { break }
            for clip in batch {
                let thumbFile = try queries.middleFrameFile(clipId: clip.id)
                cells.append(
                    ContactSheetCell(caption: "\(clip.name) (\(clip.frameCount) frames)", thumbnailFileId: thumbFile?.id)
                )
                if cells.count >= probeLimit { break clipLoop }
            }
            clipAnchor = ClipAnchor(record: batch.last!)
            if batch.count < 100 { break }
        }

        if cells.count < probeLimit {
            var fileAnchor: FileAnchor?
            let sort = FileSort.name(ascending: true)
            fileLoop: while cells.count < probeLimit {
                let batch = try queries.filesPage(
                    assetIds: [assetId], sort: sort, limit: 100, after: fileAnchor, clipFilter: .isNull
                )
                if batch.isEmpty { break }
                for file in batch {
                    guard file.mediaKind == .video || file.mediaKind == .image else { continue }
                    cells.append(ContactSheetCell(caption: file.fileName, thumbnailFileId: file.id))
                    if cells.count >= probeLimit { break fileLoop }
                }
                fileAnchor = FileAnchor(record: batch.last!, sort: sort)
                if batch.count < 100 { break }
            }
        }

        return Self.capCells(cells, cap: cap)
    }

    // MARK: Helpers

    private static func capCells(_ cells: [ContactSheetCell], cap: Int) -> (cells: [ContactSheetCell], truncated: Bool) {
        guard cells.count > cap else { return (cells, false) }
        return (Array(cells.prefix(cap)), true)
    }

    private static func mhlGenerationFilenames(destinationRoot: String) -> [String] {
        let ascmhlDir = URL(fileURLWithPath: destinationRoot).appendingPathComponent("ascmhl", isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(at: ascmhlDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return contents.filter { $0.pathExtension == "mhl" }.map(\.lastPathComponent).sorted()
    }

    /// Duplicates `CopyEngineKit.ExtraHashesJSON.decode`'s JSON shape (a
    /// flat `[String: String]` of algorithm raw value -> hex/id string).
    /// `LibraryKit` can't call that type directly — `CopyEngineKit` depends
    /// on `LibraryKit`, not the other way around — so this re-implements the
    /// same trivial decode locally rather than introducing a reverse
    /// dependency for one function. `[:]` for `nil`/unparseable input.
    static func decodeExtraHashes(_ json: String?) -> [String: String] {
        guard let json, let data = json.data(using: .utf8) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
