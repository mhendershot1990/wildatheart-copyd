import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

/// Writes a job's `wah-transfer-log/1` NDJSON file — the per-file record the
/// wildatheart server reconciles against the card manifest (replacing
/// OffShoot's undocumented transfer-log JSON).
///
/// Layout, one JSON object per line:
/// 1. header — `{"schema", "jobId", "label", "state", "sourcePath", "hashAlgos",
///    "verifyMode", "startedAt", "finishedAt", "destinations": [{id, rootPath, status}], ...}`
/// 2. one line per file — `{"path", "size", "state", "attempt",
///    "source": {algo: hash}, "destinations": {destId: {"state", "xxh64"}}, "error"?, "failureKind"?,
///    "target"?}` — `target` (path under each destination root) only for planned jobs
///    (`failureKind`: `source_changed | source_read_error | source_manifest_mismatch |
///    source_open_error | destination | paranoid_mismatch | target_exists`)
/// 3. footer — `{"summary": {"files", "done", "failed", "pending", "bytesDone"}}`
///
/// Memory: rows are streamed from a database cursor and written through a
/// small buffer, so a 250k-file job costs the same RAM as a 10-file one.
public enum TransferLogWriter {
    @discardableResult
    public static func write(
        jobId: String,
        dbPool: DatabasePool,
        to url: URL,
        extraHeader: JSONObject = [:]
    ) throws -> URL {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        FileManager.default.createFile(atPath: temp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temp)
        var buffer = BufferedLines(handle: handle)

        do {
            try dbPool.read { db in
                guard let job = try CopyJobRecord.fetchOne(db, key: jobId) else {
                    throw CopydError.notFound("job \(jobId)")
                }
                let destinations = try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
                try buffer.append(header(job: job, destinations: destinations, extra: extraHeader))
                let summary = try writeFileLines(jobId: jobId, db: db, into: &buffer)
                try buffer.append(["summary": summary])
            }
            try buffer.flush()
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        return url
    }

    private static func header(job: CopyJobRecord, destinations: [CopyDestinationRecord], extra: JSONObject) -> JSONObject {
        var header: JSONObject = [
            "schema": CopydVersion.transferLogSchema,
            "jobId": job.id,
            "label": job.label,
            "mode": job.mode.rawValue,
            "state": job.state.rawValue,
            "sourcePath": job.sourcePath,
            "hashAlgos": job.hashAlgos.split(separator: ",").map(String.init),
            "verifyMode": job.verifyMode.rawValue,
            "filesTotal": job.filesTotal,
            "bytesTotal": job.bytesTotal,
            "destinations": destinations.map { d -> JSONObject in
                ["id": d.id, "rootPath": d.rootPath, "status": d.status.rawValue]
            },
            "writer": "wah-copyd/\(CopydVersion.current)",
        ]
        if let volume = job.sourceVolumeUUID { header["sourceVolumeUUID"] = volume }
        if let startedAt = job.startedAt { header["startedAt"] = JSONLine.timestamp(startedAt) }
        if let finishedAt = job.finishedAt { header["finishedAt"] = JSONLine.timestamp(finishedAt) }
        if let summary = job.errorSummary { header["errorSummary"] = summary }
        for (key, value) in extra { header[key] = value }
        return header
    }

    /// One query, joined and ordered by task id, so consecutive rows belonging
    /// to the same task can be folded into one line without a per-task query.
    private static func writeFileLines(jobId: String, db: Database, into buffer: inout BufferedLines) throws -> JSONObject {
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT t.id AS taskId, t.relativePath, t.sizeBytes, t.state, t.attempt,
                   t.sourceXXH64, t.extraHashes, t.errorMessage, t.failureKind, t.targetBase, t.pathInTarget,
                   \(CopyTaskRecord.targetPathSQL) AS target,
                   d.destinationId, d.state AS destState, d.destXXH64
            FROM copyTask t
            LEFT JOIN copyTaskDestination d ON d.taskId = t.id
            WHERE t.jobId = ?
            ORDER BY t.relativePath, t.id
            """, arguments: [jobId])

        var counts = (files: 0, done: 0, failed: 0, pending: 0)
        var bytesDone: Int64 = 0
        var current: (taskId: String, line: JSONObject, dests: JSONObject)?

        func emit() throws {
            guard let finished = current else { return }
            var line = finished.line
            line["destinations"] = finished.dests
            try buffer.append(line)
            current = nil
        }

        while let row = try cursor.next() {
            try autoreleasepool { try fold(row) }
        }
        try emit()

        func fold(_ row: Row) throws {
            let taskId: String = row["taskId"]
            if current?.taskId != taskId {
                try emit()
                let state: String = row["state"]
                let size: Int64 = row["sizeBytes"]
                counts.files += 1
                switch state {
                case TaskState.done.rawValue: counts.done += 1; bytesDone += size
                case TaskState.failed.rawValue: counts.failed += 1
                default: counts.pending += 1
                }
                var hashes: JSONObject = [:]
                for (algo, value) in ExtraHashesJSON.decode(row["extraHashes"]) { hashes[algo.rawValue] = value }
                if let xxh: String = row["sourceXXH64"] { hashes[HashAlgorithm.xxh64.rawValue] = xxh }
                var line: JSONObject = [
                    "path": row["relativePath"] as String,
                    "size": size,
                    "state": state,
                    "attempt": row["attempt"] as Int,
                    "source": hashes,
                ]
                if let error: String = row["errorMessage"] { line["error"] = error }
                if let kind: String = row["failureKind"] { line["failureKind"] = kind }
                if row["targetBase"] != nil || row["pathInTarget"] != nil { line["target"] = row["target"] as String }
                current = (taskId, line, [:])
            }
            if let destinationId: String = row["destinationId"] {
                var dest: JSONObject = ["state": row["destState"] as String]
                if let xxh: String = row["destXXH64"] { dest["xxh64"] = xxh }
                current?.dests[destinationId] = dest
            }
        }

        return [
            "files": counts.files, "done": counts.done, "failed": counts.failed,
            "pending": counts.pending, "bytesDone": bytesDone,
        ]
    }
}

/// Accumulates encoded lines and flushes them to disk in ~256 KiB writes.
struct BufferedLines {
    let handle: FileHandle
    var pending = Data()
    var flushThreshold = 256 * 1024

    init(handle: FileHandle) {
        self.handle = handle
    }

    mutating func append(_ object: JSONObject) throws {
        pending.append(contentsOf: Array(JSONLine.encode(object).utf8))
        pending.append(0x0A)
        if pending.count >= flushThreshold { try flush() }
    }

    mutating func flush() throws {
        guard !pending.isEmpty else { return }
        try handle.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
    }
}
