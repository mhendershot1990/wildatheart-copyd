import Foundation
import GRDB

/// The report formats wah-copyd can render for a job.
public enum ReportFormat: String, CaseIterable, Sendable {
    case pdf, csv, ale

    public var fileExtension: String { rawValue }

    /// Parses a `formats`/`reports` request array; `nil` → `fallback`.
    static func parse(_ names: [String]?, fallback: [ReportFormat]) throws -> [ReportFormat] {
        guard let names else { return fallback }
        var formats: [ReportFormat] = []
        for name in names {
            guard let format = ReportFormat(rawValue: name.lowercased()) else {
                throw CopydError.badRequest("unknown report format '\(name)' (use pdf, csv, ale)")
            }
            if !formats.contains(format) { formats.append(format) }
        }
        return formats
    }
}

/// Helper-owned side tables for reports (kept out of `LibraryKit`'s schema,
/// like `copydJobRef`/`copydPlan`):
///
/// - `copydReportConfig`: the formats a job asked for on `startJob`
///   (`reports: [...]`), written automatically when it settles.
/// - `copydReportMetadata`: the job's `wah-metadata/1` records, imported from
///   the metadata NDJSON file so report queries can join clip metadata in
///   SQL, page by page, instead of holding every record in memory.
///   Re-imported whenever the file changes (size or mtime).
/// - indexes on `copyTask` for the keyset-paged report queries: ordered by
///   folder then path for a whole job, by path for one target folder.
public struct ReportStore: Sendable {
    let dbPool: DatabasePool

    public init(dbPool: DatabasePool) throws {
        self.dbPool = dbPool
        try dbPool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS copydReportConfig (
                    jobId TEXT PRIMARY KEY NOT NULL REFERENCES copyJob(id) ON DELETE CASCADE,
                    formats TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS copydReportMetadata (
                    jobId TEXT NOT NULL,
                    path TEXT NOT NULL,
                    clipId TEXT,
                    format TEXT,
                    status TEXT,
                    source TEXT,
                    codec TEXT,
                    width INTEGER,
                    height INTEGER,
                    fps TEXT,
                    durationSeconds REAL,
                    durationFrames INTEGER,
                    startTimecode TEXT,
                    audioCodec TEXT,
                    audioChannels INTEGER,
                    audioSampleRate INTEGER,
                    cameraModel TEXT,
                    cameraSerial TEXT,
                    reelName TEXT,
                    PRIMARY KEY (jobId, path)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS copydReportMetadata_clip ON copydReportMetadata(jobId, clipId);
                CREATE TABLE IF NOT EXISTS copydReportMetadataSource (
                    jobId TEXT PRIMARY KEY NOT NULL,
                    fileSize INTEGER NOT NULL,
                    modified REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS copydTask_report ON copyTask(jobId, targetBase, relativePath, id);
                CREATE INDEX IF NOT EXISTS copydTask_path ON copyTask(jobId, relativePath, id);
                """)
        }
    }

    // MARK: - Per-job config

    public func saveFormats(jobId: String, formats: [ReportFormat]) throws {
        try dbPool.write { db in
            if formats.isEmpty {
                try db.execute(sql: "DELETE FROM copydReportConfig WHERE jobId = ?", arguments: [jobId])
            } else {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO copydReportConfig (jobId, formats) VALUES (?, ?)",
                    arguments: [jobId, formats.map(\.rawValue).joined(separator: ",")]
                )
            }
        }
    }

    public func formats(jobId: String) -> [ReportFormat] {
        let csv = try? dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT formats FROM copydReportConfig WHERE jobId = ?", arguments: [jobId])
        }
        return (csv ?? nil)?.split(separator: ",").compactMap { ReportFormat(rawValue: String($0)) } ?? []
    }

    // MARK: - Metadata import

    /// Makes `copydReportMetadata` match the job's metadata file (no file →
    /// no rows). Streams the file in batches; returns the record count.
    @discardableResult
    public func syncMetadata(jobId: String, from url: URL) throws -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate

        let (stored, count) = try dbPool.read { db -> (Row?, Int) in
            (try Row.fetchOne(db, sql: "SELECT fileSize, modified FROM copydReportMetadataSource WHERE jobId = ?",
                              arguments: [jobId]),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM copydReportMetadata WHERE jobId = ?",
                              arguments: [jobId]) ?? 0)
        }
        if let size, let modified, let stored,
           stored["fileSize"] as Int64 == size, stored["modified"] as Double == modified {
            return count
        }

        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM copydReportMetadata WHERE jobId = ?", arguments: [jobId])
            try db.execute(sql: "DELETE FROM copydReportMetadataSource WHERE jobId = ?", arguments: [jobId])
        }
        guard let size, let modified else { return 0 }

        let assetId = try dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT assetId FROM copyJob WHERE id = ?", arguments: [jobId])
        }
        var seenClips: Set<String> = []
        var batch: [JSONObject] = []
        var imported = 0

        func flush() throws {
            guard !batch.isEmpty else { return }
            let records = batch
            batch.removeAll(keepingCapacity: true)
            try dbPool.write { db in
                for record in records {
                    guard let path = record["path"] as? String else { continue }
                    // Clip-level record (RED clip / image sequence): every
                    // member file of the clip inherits it in reports.
                    var clipId: String?
                    if let assetId, record["clip"] != nil {
                        clipId = try String.fetchOne(
                            db, sql: "SELECT clipId FROM file WHERE assetId = ? AND relativePath = ?",
                            arguments: [assetId, path]
                        )
                        if let id = clipId, !seenClips.insert(id).inserted { clipId = nil }
                    }
                    let fields = record["fields"] as? JSONObject ?? [:]
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO copydReportMetadata
                        (jobId, path, clipId, format, status, source, codec, width, height, fps,
                         durationSeconds, durationFrames, startTimecode, audioCodec, audioChannels,
                         audioSampleRate, cameraModel, cameraSerial, reelName)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [
                            jobId, path, clipId, record["format"] as? String, record["status"] as? String,
                            record["source"] as? String, fields["codec"] as? String, fields["width"] as? Int,
                            fields["height"] as? Int, fields["fps"] as? String, fields["durationSeconds"] as? Double,
                            fields["durationFrames"] as? Int, fields["startTimecode"] as? String,
                            fields["audioCodec"] as? String, fields["audioChannels"] as? Int,
                            fields["audioSampleRate"] as? Int, fields["cameraModel"] as? String,
                            fields["cameraSerial"] as? String, fields["reelName"] as? String,
                        ])
                    imported += 1
                }
            }
        }

        try NDJSONReader.forEachLine(of: url) { line in
            try autoreleasepool {
                guard !line.isEmpty, let record = try? JSONLine.decode(line), record["path"] is String else { return }
                batch.append(record)
                if batch.count >= 500 { try flush() }
            }
        }
        try flush()
        try dbPool.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO copydReportMetadataSource (jobId, fileSize, modified) VALUES (?, ?, ?)",
                arguments: [jobId, size, modified]
            )
        }
        return imported
    }
}
