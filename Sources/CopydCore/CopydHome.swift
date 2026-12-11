import Foundation

/// On-disk layout of the helper's state directory. Production default is
/// `~/Library/Application Support/WildAtHeart/copyd`; tests pass a temp dir.
///
/// ```
/// <home>/
///   copyd.offloadlib/        LibraryBundle (GRDB SQLite, WAL) — queue, tasks, hashes
///   transfer-logs/<job>.ndjson   wah-transfer-log/1, written when a job settles
///   manifests/<scan>.ndjson      card manifests produced by `scan`
///   metadata/<job>.ndjson        wah-metadata/1 clip metadata, written after a job settles
///   reports/<job>/               PDF/CSV/ALE reports (`report` command, or `reports` on startJob)
/// <spool>/                   server-bound events (default: ../transfer-spool)
/// ```
public struct CopydHome: Sendable {
    public let root: URL
    public let spool: URL

    public init(root: URL, spool: URL? = nil) {
        self.root = root
        self.spool = spool ?? root.deletingLastPathComponent().appendingPathComponent("transfer-spool", isDirectory: true)
    }

    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WildAtHeart/copyd", isDirectory: true)
    }

    public var libraryURL: URL { root.appendingPathComponent("copyd.offloadlib", isDirectory: true) }
    public var transferLogs: URL { root.appendingPathComponent("transfer-logs", isDirectory: true) }
    public var manifests: URL { root.appendingPathComponent("manifests", isDirectory: true) }
    public var metadata: URL { root.appendingPathComponent("metadata", isDirectory: true) }
    public var reports: URL { root.appendingPathComponent("reports", isDirectory: true) }

    public func reportsURL(jobId: String) -> URL {
        reports.appendingPathComponent(jobId, isDirectory: true)
    }

    public func metadataURL(jobId: String) -> URL {
        metadata.appendingPathComponent("\(jobId).ndjson")
    }

    public func transferLogURL(jobId: String) -> URL {
        transferLogs.appendingPathComponent("\(jobId).ndjson")
    }

    public func createDirectories() throws {
        for dir in [root, transferLogs, manifests, metadata, reports, spool] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
