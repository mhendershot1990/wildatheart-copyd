import Foundation
import GRDB
import LibraryKit

/// Accumulates in-memory byte/file progress for a running job and persists it to
/// `copyJob.bytesDone`/`filesDone` at most ~once/second (bytes) or on every file
/// completion (files), whichever comes first. Called concurrently from multiple
/// in-flight file copies, so all mutable state is behind a lock.
///
/// wah-copyd: seeded with the bytes/files of tasks already `.done` when the run
/// starts, so a resumed job's counters continue from where they left off rather
/// than restarting at zero. Also forwards throttled `EngineEvent.progress`
/// events (at most every `eventInterval`, plus one per completed file).
///
/// This is a best-effort progress signal, not the source of truth: `CopyEngine.runJob`
/// writes the authoritative final `bytesDone`/`filesDone` from actual task states once
/// the job finishes.
final class ProgressTracker: @unchecked Sendable {
    private let dbPool: DatabasePool
    private let jobId: String
    private let eventSink: (@Sendable (EngineEvent) -> Void)?
    private let eventInterval: TimeInterval
    private let lock = NSLock()

    private var bytesDoneAccum: Int64
    private var filesDoneAccum: Int
    private var lastPersist: Date = .distantPast
    private var lastEvent: Date = .distantPast

    init(
        dbPool: DatabasePool,
        jobId: String,
        baseBytes: Int64 = 0,
        baseFiles: Int = 0,
        eventSink: (@Sendable (EngineEvent) -> Void)? = nil,
        eventInterval: TimeInterval = 0.25
    ) {
        self.dbPool = dbPool
        self.jobId = jobId
        self.bytesDoneAccum = baseBytes
        self.filesDoneAccum = baseFiles
        self.eventSink = eventSink
        self.eventInterval = eventInterval
    }

    func addBytes(_ count: Int64) {
        lock.lock()
        bytesDoneAccum += count
        let now = Date()
        let shouldPersist = now.timeIntervalSince(lastPersist) >= 1.0
        if shouldPersist { lastPersist = now }
        let shouldEmit = eventSink != nil && now.timeIntervalSince(lastEvent) >= eventInterval
        if shouldEmit { lastEvent = now }
        let bytes = bytesDoneAccum
        let files = filesDoneAccum
        lock.unlock()

        if shouldPersist {
            persist(bytes: bytes, files: files)
        }
        if shouldEmit {
            eventSink?(.progress(jobId: jobId, bytesDone: bytes, filesDone: files))
        }
    }

    func fileCompleted() {
        lock.lock()
        filesDoneAccum += 1
        lastPersist = Date()
        lastEvent = lastPersist
        let bytes = bytesDoneAccum
        let files = filesDoneAccum
        lock.unlock()

        persist(bytes: bytes, files: files)
        eventSink?(.progress(jobId: jobId, bytesDone: bytes, filesDone: files))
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
