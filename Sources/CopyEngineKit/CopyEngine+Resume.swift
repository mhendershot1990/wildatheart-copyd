import Foundation
import GRDB
import LibraryKit

// wah-copyd (M3): checkpoint persistence, partial-file housekeeping and the
// card's own checksum manifest.

extension CopyEngine {
    static func resumePoint(from record: CopyTaskCheckpointRecord) -> ResumePoint {
        ResumePoint(
            offset: record.offset,
            source: SourceIdentity(
                size: record.sourceSize,
                mtimeNanos: record.sourceMtimeNanos,
                inode: UInt64(bitPattern: record.sourceInode),
                device: record.sourceDevice
            )
        )
    }

    static func saveCheckpoint(_ point: ResumePoint, taskId: String, dbPool: DatabasePool) {
        try? dbPool.write { db in
            try CopyTaskCheckpointRecord(
                taskId: taskId,
                offset: point.offset,
                sourceSize: point.source.size,
                sourceMtimeNanos: point.source.mtimeNanos,
                sourceInode: Int64(bitPattern: point.source.inode),
                sourceDevice: point.source.device,
                updatedAt: Date()
            ).insert(db, onConflict: .replace)
        }
    }

    static func deleteCheckpoint(taskId: String, dbPool: DatabasePool) {
        _ = try? dbPool.write { db in
            try CopyTaskCheckpointRecord.deleteOne(db, key: taskId)
        }
    }

    /// The `.copying` path of every checkpointed task of `jobId` at each of
    /// its destinations — the partials crash recovery must keep.
    static func checkpointedPartialPaths(jobId: String, db: Database) throws -> Set<String> {
        let targets = try String.fetchAll(db, sql: """
            SELECT cd.rootPath || '/' || \(CopyTaskDestinationRecord.targetPathSQL)
            FROM copyTaskCheckpoint c
            JOIN copyTask t ON t.id = c.taskId
            JOIN copyTaskDestination d ON d.taskId = t.id
            JOIN copyDestination cd ON cd.id = d.destinationId
            WHERE t.jobId = ?
            """, arguments: [jobId])
        return Set(targets.map { URL(fileURLWithPath: $0 + ".copying").standardizedFileURL.path })
    }

    /// The folders `jobId`'s unfinished files go into. Only these can hold its
    /// partials and backups; a destination root can be a whole NAS share, so
    /// it is never searched from the top.
    static func unfinishedFolders(jobId: String, dbPool: DatabasePool) -> Set<String> {
        (try? dbPool.read { db in
            var folders: Set<String> = []
            let targets = try String.fetchCursor(db, sql: """
                SELECT cd.rootPath || '/' || \(CopyTaskDestinationRecord.targetPathSQL)
                FROM copyTask t
                JOIN copyTaskDestination d ON d.taskId = t.id
                JOIN copyDestination cd ON cd.id = d.destinationId
                WHERE t.jobId = ? AND t.state != ?
                """, arguments: [jobId, TaskState.done.rawValue])
            while let target = try targets.next() { folders.insert((target as NSString).deletingLastPathComponent) }
            return folders
        }) ?? []
    }

    private static func contents(of folder: String) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil
        )) ?? []
    }

    /// Deletes every `*.copying` file in `folders` except those in `keeping`
    /// (standardized absolute paths).
    static func deleteStrayCopyingFiles(in folders: Set<String>, keeping: Set<String>) {
        for url in folders.flatMap(contents(of:)) where url.pathExtension == "copying" {
            if keeping.contains(url.standardizedFileURL.path) { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Crash recovery for safe replace (`ExistingTargets`): a backup named
    /// with the tag of one of this job's not-done tasks means the process died
    /// between renaming the original aside and settling the new copy, so the
    /// original goes back to its path (replacing the unverified copy). A
    /// backup of a `done` task — only possible if deleting it failed after the
    /// copy verified — is left alone: the verified copy stays authoritative.
    /// (Each task's next attempt also restores its own backup first, so this
    /// mainly covers jobs that are never resumed.)
    static func restoreReplaceBackups(jobId: String, folders: Set<String>, dbPool: DatabasePool) {
        let tags = Set((try? dbPool.read { db in
            try String.fetchAll(
                db, sql: "SELECT id FROM copyTask WHERE jobId = ? AND state != ?",
                arguments: [jobId, TaskState.done.rawValue]
            )
        })?.map(ExistingTargets.tag(for:)) ?? [])
        guard !tags.isEmpty else { return }
        for url in folders.flatMap(contents(of:)) {
            guard let backup = ExistingTargets.parseBackup(url), tags.contains(backup.tag) else { continue }
            _ = ExistingTargets.restoreBackup(for: backup.finalURL, tag: backup.tag)
        }
    }

    /// Cancel: a cancelled job never resumes, so its kept partials and
    /// checkpoints are garbage.
    static func discardPartials(jobId: String, dbPool: DatabasePool) {
        _ = try? dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM copyTaskCheckpoint WHERE taskId IN (SELECT id FROM copyTask WHERE jobId = ?)",
                arguments: [jobId]
            )
        }
        deleteStrayCopyingFiles(in: unfinishedFolders(jobId: jobId, dbPool: dbPool), keeping: [])
    }
}

/// wah-copyd (M3): the checksums a camera (or an earlier tool) recorded on
/// the card itself, in an `ascmhl/` folder at the card root (every
/// generation, later ones overriding earlier) or MHL v1 files at the root.
/// The source is verified against these before it can count as copied.
struct CardManifest: Sendable {
    let hashesByPath: [String: [HashAlgorithm: String]]

    /// Every algorithm the manifest uses — the job computes them all.
    var algorithms: Set<HashAlgorithm> {
        Set(hashesByPath.values.flatMap(\.keys))
    }

    static func load(sourceRoot: URL) -> CardManifest? {
        let fm = FileManager.default
        var files: [URL] = []
        let ascmhl = sourceRoot.appendingPathComponent("ascmhl", isDirectory: true)
        if let generations = try? fm.contentsOfDirectory(at: ascmhl, includingPropertiesForKeys: nil) {
            files = generations.filter { $0.pathExtension.lowercased() == "mhl" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }  // `NNNN_…` sequence order
        }
        if files.isEmpty, let rootItems = try? fm.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: nil) {
            files = rootItems.filter { $0.pathExtension.lowercased() == "mhl" }.sorted { $0.path < $1.path }
        }
        guard !files.isEmpty else { return nil }

        var merged: [String: [HashAlgorithm: String]] = [:]
        for file in files {
            guard let result = try? MHLReader.read(fileAt: file) else { continue }
            for entry in result.entries where !entry.hashes.isEmpty {
                merged[entry.relativePath, default: [:]].merge(entry.hashes) { _, new in new }
            }
        }
        return merged.isEmpty ? nil : CardManifest(hashesByPath: merged)
    }

    /// `nil` when `path` isn't listed, or every algorithm both sides have agrees.
    func mismatch(path: String, against sourceHashes: [HashAlgorithm: String]) -> String? {
        guard let expected = hashesByPath[path] else { return nil }
        for (algo, value) in expected {
            guard let actual = sourceHashes[algo] else { continue }
            if actual.lowercased() != value.lowercased() {
                return "source doesn't match the card's own manifest (\(algo.rawValue): expected \(value), read \(actual))"
            }
        }
        return nil
    }
}
