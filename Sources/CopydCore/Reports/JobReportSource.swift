import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

/// Which tasks a report covers.
public enum ReportScope: Sendable, Equatable {
    /// Every task of the job.
    case job
    /// Only tasks written under one target folder (`nil`: an unplanned job's
    /// destination root) — the scope of one ASC-MHL history.
    case folder(String?)

    var targetBase: String?? {
        if case let .folder(base) = self { return .some(base) }
        return nil
    }
}

/// Clip metadata joined from `copydReportMetadata` (the job's
/// `wah-metadata/1` records): the file's own record, else its clip's.
public struct ReportMetadata: Sendable, Equatable {
    public var format: String?
    public var status: String?
    public var codec: String?
    public var width: Int?
    public var height: Int?
    public var fps: String?
    public var durationSeconds: Double?
    public var durationFrames: Int?
    public var startTimecode: String?
    public var reelName: String?
    public var cameraModel: String?
    public var audioChannels: Int?
    public var audioSampleRate: Int?

    static let columns = """
        COALESCE(m.format, mc.format) AS mFormat, COALESCE(m.status, mc.status) AS mStatus,
        COALESCE(m.codec, mc.codec, m.audioCodec, mc.audioCodec) AS mCodec,
        COALESCE(m.width, mc.width) AS mWidth, COALESCE(m.height, mc.height) AS mHeight,
        COALESCE(m.fps, mc.fps) AS mFps, COALESCE(m.durationSeconds, mc.durationSeconds) AS mDurSec,
        COALESCE(m.durationFrames, mc.durationFrames) AS mDurFrames,
        COALESCE(m.startTimecode, mc.startTimecode) AS mTC, COALESCE(m.reelName, mc.reelName) AS mReel,
        COALESCE(m.cameraModel, mc.cameraModel) AS mCamera,
        COALESCE(m.audioChannels, mc.audioChannels) AS mAudioCh,
        COALESCE(m.audioSampleRate, mc.audioSampleRate) AS mAudioRate
        """

    init?(row: Row) {
        format = row["mFormat"]; status = row["mStatus"]; codec = row["mCodec"]
        width = row["mWidth"]; height = row["mHeight"]; fps = row["mFps"]
        durationSeconds = row["mDurSec"]; durationFrames = row["mDurFrames"]
        startTimecode = row["mTC"]; reelName = row["mReel"]; cameraModel = row["mCamera"]
        audioChannels = row["mAudioCh"]; audioSampleRate = row["mAudioRate"]
        if format == nil, status == nil { return nil }
    }

    public var resolution: String? {
        guard let width, let height else { return nil }
        return "\(width)x\(height)"
    }

    public var fpsValue: Double? { fps.flatMap(FFprobe.fpsValue) }

    /// `23.976`, `24`, `29.97` …
    public var fpsText: String? { fpsValue.map(ReportFormatting.fps) }

    /// Frames, from the frame count or seconds × fps.
    public var frames: Int? {
        if let durationFrames { return durationFrames }
        guard let durationSeconds, let fps = fpsValue else { return nil }
        return Int((durationSeconds * fps).rounded())
    }
}

/// One copy task (a source file of the job), as reports show it.
public struct JobReportFile: Sendable {
    public struct Destination: Sendable {
        public var state: String
        public var xxh64: String?
        /// Path under this destination's root.
        public var targetPath: String
    }

    public var taskId: String
    public var relativePath: String
    public var targetBase: String?
    public var sizeBytes: Int64
    public var state: String
    public var attempt: Int
    public var errorMessage: String?
    public var failureKind: String?
    public var mediaKind: String?
    public var clipName: String?
    /// Algorithm raw value → hash.
    public var hashes: [String: String]
    public var metadata: ReportMetadata?
    /// Destination id → state on that destination.
    public var destinations: [String: Destination]

    /// Path under the root of its first destination, or in the reported folder.
    public var targetPath: String
    public var fileName: String { (relativePath as NSString).lastPathComponent }
    public var verifiedCopies: Int { destinations.values.filter { $0.state == "verified" }.count }
}

/// One media item: a clip (RED clip, image sequence) or a loose video/audio
/// file, aggregated over its files.
public struct ReportMediaItem: Sendable {
    public var name: String
    public var firstPath: String
    public var targetBase: String?
    public var clipType: String?
    public var mediaKind: String?
    public var files: Int
    public var bytes: Int64
    public var done: Int
    public var failed: Int
    /// Files with a copy that was never read back (`verifyMode` `none`).
    public var unverified: Int
    public var metadata: ReportMetadata?

    /// The first file's path under the destination root.
    public var targetPath: String
    public var statusText: String {
        if failed > 0 { return "FAILED (\(failed))" }
        if done < files { return "\(files - done) pending" }
        return unverified > 0 ? "Copied, not verified" : "OK"
    }
}

/// One folder (target folder + card directory).
public struct ReportFolder: Sendable {
    public var targetBase: String?
    public var directory: String
    public var files: Int
    public var bytes: Int64
    public var done: Int
    public var failed: Int

    public var path: String {
        let parts = [targetBase, directory.isEmpty ? nil : directory].compactMap { $0 }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
}

/// Small, bounded summary of a job (or one folder of it).
public struct ReportSummary: Sendable {
    public struct Destination: Sendable {
        public var id: String
        public var rootPath: String
        public var status: String
        public var verifiedFiles: Int
        public var verifiedBytes: Int64
        /// Copied, but never read back (`verifyMode` `none`).
        public var unverifiedFiles: Int
        public var unverifiedBytes: Int64
        public var failedFiles: Int
        /// ASC-MHL generation files found for this destination (per target
        /// folder), capped.
        public var mhlGenerations: [String]
    }

    public var job: CopyJobRecord
    public var asset: AssetRecord?
    public var scope: ReportScope
    public var hashAlgos: [String]
    public var destinations: [Destination]
    public var files: Int
    public var bytes: Int64
    public var done: Int
    public var doneBytes: Int64
    public var failed: Int
    public var pending: Int
    public var clips: Int
    public var targetFolders: Int
    /// Metadata status → record count (for this scope's files).
    public var metadataCounts: [String: Int]
    public var externalRef: String?

    public var title: String {
        switch scope {
        case .job: return job.label
        case let .folder(base): return base.map { "\(job.label) — \($0)" } ?? job.label
        }
    }
}

/// Read-only report queries over the library + `copydReportMetadata`.
///
/// Memory: nothing here loads a job's tasks at once. Per-file rows are
/// keyset-paged (`pageSize` rows per read, ordered by target folder then
/// path, backed by the `copydTask_report` index); media items and folders
/// are aggregated by SQLite (`GROUP BY`) and read through a cursor, with a
/// `limit` wherever a renderer only shows the first N.
public struct JobReportSource: Sendable {
    public let dbPool: DatabasePool
    public let jobId: String
    public let scope: ReportScope
    public var pageSize = 500

    public init(dbPool: DatabasePool, jobId: String, scope: ReportScope) {
        self.dbPool = dbPool
        self.jobId = jobId
        self.scope = scope
    }

    /// The job's tasks, each with one target: that at its first destination,
    /// or, for one target folder, the one in that folder.
    private var tasks: String {
        guard let base = scope.targetBase else { return "copyTask t" }
        let folder = base.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL"
        return """
            (SELECT t.id, t.jobId, t.fileId, t.relativePath, t.sizeBytes, t.state, t.attempt, t.sourceXXH64,
                    t.extraHashes, t.errorMessage, t.failureKind, d.targetBase, d.pathInTarget
             FROM copyTask t JOIN copyTaskDestination d ON d.taskId = t.id
             WHERE d.destinationId = (SELECT MIN(x.destinationId) FROM copyTaskDestination x
                                      WHERE x.taskId = t.id AND x.targetBase IS \(folder))) t
            """
    }

    /// Every target folder of the job, across its destinations.
    static func folders(jobId: String, _ db: Database) throws -> [String?] {
        try String?.fetchAll(db, sql: """
            SELECT DISTINCT d.targetBase FROM copyTaskDestination d
            JOIN copyDestination cd ON cd.id = d.destinationId
            WHERE cd.jobId = ? ORDER BY d.targetBase
            """, arguments: [jobId])
    }

    // MARK: - Summary

    public func summary(ref: JSONObject = [:]) throws -> ReportSummary {
        return try dbPool.read { db in
            guard let job = try CopyJobRecord.fetchOne(db, key: jobId) else {
                throw CopydError.notFound("job \(jobId)")
            }
            let asset = try job.assetId.flatMap { try AssetRecord.fetchOne(db, key: $0) }
            let destinations = try CopyDestinationRecord.filter(Column("jobId") == jobId)
                .order(sql: "rowid").fetchAll(db)

            var files = 0, done = 0, failed = 0, pending = 0
            var bytes: Int64 = 0, doneBytes: Int64 = 0
            for row in try Row.fetchAll(db, sql: """
                SELECT t.state, COUNT(*) AS n, TOTAL(t.sizeBytes) AS b FROM \(tasks) WHERE t.jobId = ? GROUP BY t.state
                """, arguments: [jobId]) {
                let n: Int = row["n"], b = Int64(row["b"] as Double)
                files += n; bytes += b
                switch row["state"] as String {
                case TaskState.done.rawValue: done += n; doneBytes += b
                case TaskState.failed.rawValue: failed += n
                default: pending += n
                }
            }

            var perDest: [String: (verified: Int, bytes: Int64, unverified: Int, unverifiedBytes: Int64, failed: Int)] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT d.destinationId, d.state, COUNT(*) AS n, TOTAL(t.sizeBytes) AS b
                FROM \(tasks) JOIN copyTaskDestination d ON d.taskId = t.id
                WHERE t.jobId = ? GROUP BY d.destinationId, d.state
                """, arguments: [jobId]) {
                let id: String = row["destinationId"]
                var entry = perDest[id] ?? (0, 0, 0, 0, 0)
                switch row["state"] as String {
                case TaskDestinationState.verified.rawValue:
                    entry.verified += row["n"] as Int; entry.bytes += Int64(row["b"] as Double)
                case TaskDestinationState.written.rawValue:
                    entry.unverified += row["n"] as Int; entry.unverifiedBytes += Int64(row["b"] as Double)
                case TaskDestinationState.failed.rawValue:
                    entry.failed += row["n"] as Int
                default: break
                }
                perDest[id] = entry
            }

            let clips = try Int.fetchOne(db, sql: """
                SELECT COUNT(DISTINCT f.clipId) FROM \(tasks) JOIN file f ON f.id = t.fileId WHERE t.jobId = ?
                """, arguments: [jobId]) ?? 0
            let bases = try scope.targetBase.map { [$0] } ?? Self.folders(jobId: jobId, db)

            var metadataCounts: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT m.status, COUNT(*) AS n FROM copydReportMetadata m
                WHERE m.jobId = ? AND m.path IN (SELECT t.relativePath FROM \(tasks) WHERE t.jobId = ?)
                GROUP BY m.status
                """, arguments: [jobId, jobId]) {
                metadataCounts[(row["status"] as String?) ?? "unknown"] = row["n"]
            }

            let reportDestinations = destinations.map { dest -> ReportSummary.Destination in
                let counts = perDest[dest.id] ?? (0, 0, 0, 0, 0)
                return ReportSummary.Destination(
                    id: dest.id, rootPath: dest.rootPath, status: dest.status.rawValue,
                    verifiedFiles: counts.verified, verifiedBytes: counts.bytes,
                    unverifiedFiles: counts.unverified, unverifiedBytes: counts.unverifiedBytes, failedFiles: counts.failed,
                    mhlGenerations: Self.mhlGenerations(root: dest.rootPath, bases: bases, cap: 12)
                )
            }
            return ReportSummary(
                job: job, asset: asset, scope: scope,
                hashAlgos: job.hashAlgos.split(separator: ",").map(String.init),
                destinations: reportDestinations,
                files: files, bytes: bytes, done: done, doneBytes: doneBytes, failed: failed, pending: pending,
                clips: clips, targetFolders: bases.compactMap { $0 }.count,
                metadataCounts: metadataCounts, externalRef: ref["externalRef"] as? String
            )
        }
    }

    /// `<base>/ascmhl/NNNN_….mhl` names (with the base, for planned jobs).
    static func mhlGenerations(root: String, bases: [String?], cap: Int) -> [String] {
        var names: [String] = []
        for base in bases.isEmpty ? [nil] : bases {
            var folder = URL(fileURLWithPath: root)
            if let base { folder.appendPathComponent(base) }
            folder.appendPathComponent("ascmhl", isDirectory: true)
            let found = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix(".mhl") }.sorted()
            names += found.map { name in base.map { "\($0)/ascmhl/\(name)" } ?? "ascmhl/\(name)" }
            if names.count >= cap { return Array(names.prefix(cap)) + ["…"] }
        }
        return names
    }

    // MARK: - Per-file rows (keyset-paged)

    /// Target folders in scope, in report order.
    public func targetBases() throws -> [String?] {
        if let base = scope.targetBase { return [base] }
        return try dbPool.read { db in
            try String?.fetchAll(db, sql: """
                SELECT DISTINCT targetBase FROM copyTask WHERE jobId = ? ORDER BY targetBase
                """, arguments: [jobId])
        }
    }

    /// Streams every task in scope, `pageSize` rows per read transaction,
    /// ordered by target folder then path. Stops early when `body` returns
    /// `false`.
    public func forEachFile(_ body: ([JobReportFile]) throws -> Bool) throws {
        for base in try targetBases() {
            var after: (path: String, id: String)?
            while true {
                let page = try filePage(base: base, after: after)
                if page.isEmpty { break }
                let keepGoing = try autoreleasepool { try body(page) }
                if !keepGoing { return }
                if page.count < pageSize { break }
                after = (page.last!.relativePath, page.last!.taskId)
            }
        }
    }

    private func filePage(base: String?, after: (path: String, id: String)?) throws -> [JobReportFile] {
        try dbPool.read { db in
            var sql = """
                SELECT t.id, t.relativePath, t.targetBase, \(CopyTaskRecord.targetPathSQL) AS target, t.sizeBytes, t.state, t.attempt, t.sourceXXH64,
                       t.extraHashes, t.errorMessage, t.failureKind, f.mediaKind, c.name AS clipName,
                       \(ReportMetadata.columns)
                FROM \(tasks)
                LEFT JOIN file f ON f.id = t.fileId
                LEFT JOIN clip c ON c.id = f.clipId
                LEFT JOIN copydReportMetadata m ON m.jobId = t.jobId AND m.path = t.relativePath
                LEFT JOIN copydReportMetadata mc ON mc.jobId = t.jobId AND mc.clipId = f.clipId
                WHERE t.jobId = ? AND t.targetBase IS ?
                """
            var args: StatementArguments = [jobId, base]
            if let after {
                sql += " AND (t.relativePath > ? OR (t.relativePath = ? AND t.id > ?))"
                args += [after.path, after.path, after.id]
            }
            sql += " ORDER BY t.relativePath, t.id LIMIT ?"
            args += [pageSize]

            var rows: [JobReportFile] = []
            for row in try Row.fetchAll(db, sql: sql, arguments: args) {
                var hashes: [String: String] = [:]
                for (algo, value) in ExtraHashesJSON.decode(row["extraHashes"]) { hashes[algo.rawValue] = value }
                if let xxh: String = row["sourceXXH64"] { hashes[HashAlgorithm.xxh64.rawValue] = xxh }
                rows.append(JobReportFile(
                    taskId: row["id"], relativePath: row["relativePath"], targetBase: row["targetBase"],
                    sizeBytes: row["sizeBytes"], state: row["state"], attempt: row["attempt"],
                    errorMessage: row["errorMessage"], failureKind: row["failureKind"],
                    mediaKind: row["mediaKind"], clipName: row["clipName"], hashes: hashes,
                    metadata: ReportMetadata(row: row), destinations: [:], targetPath: row["target"]
                ))
            }
            guard !rows.isEmpty else { return rows }
            var index: [String: Int] = [:]
            for (i, row) in rows.enumerated() { index[row.taskId] = i }
            let placeholders = Array(repeating: "?", count: rows.count).joined(separator: ",")
            for dest in try Row.fetchAll(db, sql: """
                SELECT d.taskId, d.destinationId, d.state, d.destXXH64, \(CopyTaskDestinationRecord.targetPathSQL) AS target
                FROM copyTaskDestination d JOIN copyTask t ON t.id = d.taskId WHERE d.taskId IN (\(placeholders))
                """, arguments: StatementArguments(rows.map(\.taskId))) {
                guard let i = index[dest["taskId"] as String] else { continue }
                rows[i].destinations[dest["destinationId"] as String] =
                    .init(state: dest["state"], xxh64: dest["destXXH64"], targetPath: dest["target"])
            }
            return rows
        }
    }

    // MARK: - Aggregates (cursor-read, SQLite does the grouping)

    /// Clips and loose video/audio files (stills and sidecars are only
    /// counted per folder). `limit`: stop after that many items.
    public func forEachMediaItem(limit: Int? = nil, _ body: (ReportMediaItem) throws -> Void) throws {
        try dbPool.read { db in
            let cursor = try Row.fetchCursor(db, sql: """
                WITH items AS (
                    SELECT MIN(t.relativePath) AS firstPath, MIN(\(CopyTaskRecord.targetPathSQL)) AS target,
                           t.targetBase AS base, f.clipId AS clipId,
                           c.name AS clipName, c.clipType AS clipType, MAX(f.mediaKind) AS kind,
                           COUNT(*) AS files, TOTAL(t.sizeBytes) AS bytes,
                           SUM(t.state = 'done') AS done, SUM(t.state = 'failed') AS failed,
                           SUM(EXISTS (SELECT 1 FROM copyTaskDestination d
                                       WHERE d.taskId = t.id AND d.state = 'written')) AS unverified
                    FROM \(tasks)
                    JOIN file f ON f.id = t.fileId
                    LEFT JOIN clip c ON c.id = f.clipId
                    WHERE t.jobId = ? AND (f.clipId IS NOT NULL OR f.mediaKind IN ('video', 'audio'))
                    GROUP BY t.targetBase, COALESCE(f.clipId, t.id)
                )
                SELECT items.*, \(ReportMetadata.columns)
                FROM items
                LEFT JOIN copydReportMetadata m ON m.jobId = ? AND m.path = items.firstPath
                LEFT JOIN copydReportMetadata mc ON mc.jobId = ? AND mc.clipId = items.clipId
                ORDER BY items.base, items.firstPath
                LIMIT ?
                """, arguments: [jobId, jobId, jobId, limit ?? -1])
            while let row = try cursor.next() {
                let firstPath: String = row["firstPath"]
                let stem = ((firstPath as NSString).lastPathComponent as NSString).deletingPathExtension
                try body(ReportMediaItem(
                    name: row["clipName"] ?? stem, firstPath: firstPath, targetBase: row["base"],
                    clipType: row["clipType"], mediaKind: row["kind"], files: row["files"],
                    bytes: Int64(row["bytes"] as Double), done: row["done"], failed: row["failed"],
                    unverified: row["unverified"], metadata: ReportMetadata(row: row), targetPath: row["target"]
                ))
            }
        }
    }

    public func mediaItemCount() throws -> Int {
        return try dbPool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM (
                    SELECT 1 FROM \(tasks) JOIN file f ON f.id = t.fileId
                    WHERE t.jobId = ? AND (f.clipId IS NOT NULL OR f.mediaKind IN ('video', 'audio'))
                    GROUP BY t.targetBase, COALESCE(f.clipId, t.id)
                )
                """, arguments: [jobId]) ?? 0
        }
    }

    /// Per (target folder, card directory) totals, at most `limit` folders.
    public func folders(limit: Int) throws -> (folders: [ReportFolder], total: Int) {
        return try dbPool.read { db in
            db.add(function: Self.dirname)
            let grouped = """
                SELECT t.targetBase AS base, copyd_dirname(\(CopyTaskRecord.pathInTargetSQL)) AS dir, COUNT(*) AS files,
                       TOTAL(t.sizeBytes) AS bytes, SUM(t.state = 'done') AS done, SUM(t.state = 'failed') AS failed
                FROM \(tasks) WHERE t.jobId = ? GROUP BY base, dir
                """
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM (\(grouped))", arguments: [jobId]) ?? 0
            let folders = try Row.fetchAll(db, sql: grouped + " ORDER BY base, dir LIMIT ?", arguments: [jobId, limit])
                .map { row in
                    ReportFolder(targetBase: row["base"], directory: row["dir"], files: row["files"],
                                 bytes: Int64(row["bytes"] as Double), done: row["done"], failed: row["failed"])
                }
            return (folders, total)
        }
    }

    /// Failed tasks, at most `limit`.
    public func failures(limit: Int) throws -> [JobReportFile] {
        return try dbPool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id, t.relativePath, t.targetBase, \(CopyTaskRecord.targetPathSQL) AS target, t.sizeBytes, t.state, t.attempt, t.errorMessage, t.failureKind
                FROM \(tasks) WHERE t.jobId = ? AND t.state = 'failed'
                ORDER BY t.targetBase, t.relativePath LIMIT ?
                """, arguments: [jobId, limit]).map { row in
                JobReportFile(
                    taskId: row["id"], relativePath: row["relativePath"], targetBase: row["targetBase"],
                    sizeBytes: row["sizeBytes"], state: row["state"], attempt: row["attempt"],
                    errorMessage: row["errorMessage"], failureKind: row["failureKind"],
                    mediaKind: nil, clipName: nil, hashes: [:], metadata: nil, destinations: [:],
                    targetPath: row["target"]
                )
            }
        }
    }

    static let dirname = DatabaseFunction("copyd_dirname", argumentCount: 1, pure: true) { values in
        guard let path = String.fromDatabaseValue(values[0]) else { return nil }
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
}

/// Shared text formatting for the report writers.
enum ReportFormatting {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func fps(_ value: Double) -> String {
        let text = String(format: "%.3f", value)
        var trimmed = text
        while trimmed.hasSuffix("0") { trimmed.removeLast() }
        if trimmed.hasSuffix(".") { trimmed.removeLast() }
        return trimmed
    }

    static func duration(seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    /// Frames → `HH:MM:SS:FF` at a nominal (rounded) frame rate.
    static func timecode(frames: Int, fps: Double) -> String {
        let nominal = max(1, Int(fps.rounded()))
        let ff = frames % nominal, totalSeconds = frames / nominal
        return String(format: "%02d:%02d:%02d:%02d", totalSeconds / 3600, (totalSeconds / 60) % 60, totalSeconds % 60, ff)
    }

    /// `HH:MM:SS:FF` → frames (non-drop only; `nil` for drop-frame `;`).
    static func frames(timecode: String, fps: Double) -> Int? {
        guard !timecode.contains(";") else { return nil }
        let parts = timecode.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 4 else { return nil }
        let nominal = max(1, Int(fps.rounded()))
        return ((parts[0] * 60 + parts[1]) * 60 + parts[2]) * nominal + parts[3]
    }

    static func truncateMiddle(_ text: String, max: Int) -> String {
        guard text.count > max, max > 3 else { return text }
        let keep = (max - 1) / 2
        return "\(text.prefix(keep))…\(text.suffix(max - 1 - keep))"
    }

    static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        return formatter
    }()
}
