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

    /// `<root>/<relativePath>.copying` for every checkpointed task of `jobId`
    /// at every destination root — the partials crash recovery must keep.
    static func checkpointedPartialPaths(jobId: String, destinationRoots: [String], db: Database) throws -> Set<String> {
        let relativePaths = try String.fetchAll(db, sql: """
            SELECT COALESCE(t.targetBase || '/' || t.relativePath, t.relativePath) FROM copyTaskCheckpoint c
            JOIN copyTask t ON t.id = c.taskId
            WHERE t.jobId = ?
            """, arguments: [jobId])
        var paths: Set<String> = []
        for root in destinationRoots {
            for relativePath in relativePaths {
                paths.insert(URL(fileURLWithPath: root).appendingPathComponent(relativePath + ".copying").standardizedFileURL.path)
            }
        }
        return paths
    }

    /// Deletes every `*.copying` file under `root` except those in `keeping`
    /// (standardized absolute paths).
    static func deleteStrayCopyingFiles(under root: URL, keeping: Set<String>) {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return
        }
        for case let url as URL in enumerator where url.pathExtension == "copying" {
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
    static func restoreReplaceBackups(jobId: String, destinationRoots: [String], dbPool: DatabasePool) {
        let tags = Set((try? dbPool.read { db in
            try String.fetchAll(
                db, sql: "SELECT id FROM copyTask WHERE jobId = ? AND state != ?",
                arguments: [jobId, TaskState.done.rawValue]
            )
        })?.map(ExistingTargets.tag(for:)) ?? [])
        guard !tags.isEmpty else { return }
        for root in destinationRoots {
            guard let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil
            ) else { continue }
            for case let url as URL in enumerator {
                guard let backup = ExistingTargets.parseBackup(url), tags.contains(backup.tag) else { continue }
                _ = ExistingTargets.restoreBackup(for: backup.finalURL, tag: backup.tag)
            }
        }
    }

    /// Cancel: a cancelled job never resumes, so its kept partials and
    /// checkpoints are garbage.
    static func discardPartials(jobId: String, dbPool: DatabasePool) {
        let roots = (try? dbPool.write { db -> [String] in
            try db.execute(
                sql: "DELETE FROM copyTaskCheckpoint WHERE taskId IN (SELECT id FROM copyTask WHERE jobId = ?)",
                arguments: [jobId]
            )
            return try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db).map(\.rootPath)
        }) ?? []
        for root in roots {
            deleteStrayCopyingFiles(under: URL(fileURLWithPath: root), keeping: [])
        }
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
