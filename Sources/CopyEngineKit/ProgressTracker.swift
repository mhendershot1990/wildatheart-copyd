import Foundation
import GRDB
import LibraryKit

/// Accumulates in-memory byte/file progress for a running job and persists it to
/// `copyJob.bytesDone`/`filesDone` at most ~once/second (bytes) or on every file
/// completion (files), whichever comes first. Called concurrently from multiple
/// in-flight file copies, so all mutable state is behind a lock.
///
/// This is a best-effort progress signal, not the source of truth: `CopyEngine.start`
/// writes the authoritative final `bytesDone`/`filesDone` from actual task states once
/// the job finishes.
final class ProgressTracker: @unchecked Sendable {
    private let dbPool: DatabasePool
    private let jobId: String
    private let lock = NSLock()

    private var bytesDoneAccum: Int64 = 0
    private var filesDoneAccum: Int = 0
    private var lastPersist: Date = .distantPast

    init(dbPool: DatabasePool, jobId: String) {
        self.dbPool = dbPool
        self.jobId = jobId
    }

    func addBytes(_ count: Int64) {
        lock.lock()
        bytesDoneAccum += count
        let shouldPersist = Date().timeIntervalSince(lastPersist) >= 1.0
        if shouldPersist { lastPersist = Date() }
        let bytes = bytesDoneAccum
        let files = filesDoneAccum
        lock.unlock()

        if shouldPersist {
            persist(bytes: bytes, files: files)
        }
    }

    func fileCompleted() {
        lock.lock()
        filesDoneAccum += 1
        lastPersist = Date()
        let bytes = bytesDoneAccum
        let files = filesDoneAccum
        lock.unlock()

        persist(bytes: bytes, files: files)
    }

    private func persist(bytes: Int64, files: Int) {
        try? dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            job.bytesDone = bytes
            job.filesDone = files
            try job.update(db)
        }
    }
}
