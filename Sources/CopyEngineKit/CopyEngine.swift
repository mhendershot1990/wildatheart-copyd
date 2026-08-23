import Foundation
import GRDB
import LibraryKit

/// Runs offload/index jobs: scans a source into a `LibraryBundle`'s database, then
/// copies (or, in `.index` mode, just hashes) every file, verifying every destination
/// byte-for-byte.
///
/// Actor-based and fully in-process for v1. Pause/resume/cancel and the serial
/// multi-job queue are out of scope for this milestone (M4); the per-file pipeline
/// (`CopyPipeline.copyAndVerify`) is written as a pure function of paths+config so it
/// can move out-of-process later without changing the state machine here.
public actor CopyEngine {
    private let bundle: LibraryBundle
    private let config: CopyEngineConfig

    public init(bundle: LibraryBundle, config: CopyEngineConfig = CopyEngineConfig()) {
        self.bundle = bundle
        self.config = config
    }

    // MARK: - Job creation

    /// Scans `source` and, in one transaction, creates the asset/file rows plus the
    /// copyJob/copyDestination/copyTask/copyTaskDestination rows describing the work.
    /// Returns the new job's id. Does not start the job.
    ///
    /// - `mode: .offload` with N destinations creates N copyTaskDestination rows per
    ///   file, one per destination.
    /// - `mode: .index` is expected to be called with an empty `destinations` array:
    ///   the same rows are created, just with zero destinations, so each task is a
    ///   hash-only read of the source with no writes.
    public func createJob(
        source: URL,
        destinations: [URL],
        label: String,
        targetFolderId: String,
        mode: JobMode
    ) throws -> String {
        let scanned = try FileScanner.scan(root: source)
        let bytesTotal = scanned.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let filesTotal = scanned.count
        let now = Date()
        let jobId = UUID().uuidString
        let assetId = UUID().uuidString

        try bundle.dbPool.write { db in
            // Simplest option for v1: an asset is always registered as `.folder`.
            // Distinguishing a bona fide camera-card volume root would need volume
            // metadata (e.g. checking against mounted-volume roots) that this
            // milestone doesn't have a source for yet; `.cameraCard` classification
            // is left for a later milestone that has that context.
            let asset = AssetRecord(
                id: assetId,
                folderId: targetFolderId,
                name: source.lastPathComponent,
                kind: .folder,
                originPath: source.path,
                registeredAt: now,
                registrationMode: mode == .offload ? .offload : .indexed,
                totalBytes: bytesTotal,
                fileCount: filesTotal
            )
            try asset.insert(db)

            var fileIds: [String: String] = [:] // relativePath -> file id
            for scannedFile in scanned {
                let fileId = UUID().uuidString
                fileIds[scannedFile.relativePath] = fileId
                try FileRecord(
                    id: fileId,
                    assetId: assetId,
                    relativePath: scannedFile.relativePath,
                    fileName: scannedFile.fileName,
                    ext: scannedFile.ext,
                    sizeBytes: scannedFile.sizeBytes,
                    modDate: scannedFile.modDate,
                    mediaKind: scannedFile.mediaKind,
                    thumbState: .none
                ).insert(db)
            }

            try CopyJobRecord(
                id: jobId,
                createdAt: now,
                label: label,
                state: .scheduled,
                mode: mode,
                sourcePath: source.path,
                assetId: assetId,
                bytesTotal: bytesTotal,
                filesTotal: filesTotal
            ).insert(db)

            var destinationIds: [String] = []
            for destination in destinations {
                let destinationId = UUID().uuidString
                destinationIds.append(destinationId)
                try CopyDestinationRecord(id: destinationId, jobId: jobId, rootPath: destination.path).insert(db)
            }

            for scannedFile in scanned {
                let taskId = UUID().uuidString
                try CopyTaskRecord(
                    id: taskId,
                    jobId: jobId,
                    fileId: fileIds[scannedFile.relativePath],
                    sourcePath: source.appendingPathComponent(scannedFile.relativePath).path,
                    relativePath: scannedFile.relativePath,
                    sizeBytes: scannedFile.sizeBytes,
                    state: .pending
                ).insert(db)

                for destinationId in destinationIds {
                    try CopyTaskDestinationRecord(
                        taskId: taskId,
                        destinationId: destinationId,
                        state: .pending
                    ).insert(db)
                }
            }
        }

        return jobId
    }

    // MARK: - Running a job

    /// Runs a job to completion: marks it `running`, processes every pending task
    /// (bounded to `config.maxConcurrentFiles` concurrent files), then marks it
    /// `completed` if every task ended `done`, or `failed` with an `errorSummary`
    /// otherwise. Returns once the whole job has finished (or failed) — M4 will move
    /// this to a detachable/resumable queue.
    public func start(jobId: String) async throws {
        let dbPool = bundle.dbPool

        try await dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else {
                throw CopyEngineError.jobNotFound(jobId)
            }
            job.state = .running
            job.startedAt = Date()
            try job.update(db)
        }

        let tasks = try await dbPool.read { db in
            try CopyTaskRecord
                .filter(Column("jobId") == jobId)
                .filter(Column("state") == TaskState.pending.rawValue)
                .order(Column("id"))
                .fetchAll(db)
        }
        let destinations = try await dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }

        let tracker = ProgressTracker(dbPool: dbPool, jobId: jobId)
        let config = self.config

        await withTaskGroup(of: Void.self) { group in
            var iterator = tasks.makeIterator()
            var inFlight = 0

            func startNext() {
                guard let task = iterator.next() else { return }
                inFlight += 1
                group.addTask {
                    Self.runTask(task, destinations: destinations, dbPool: dbPool, config: config, tracker: tracker)
                }
            }

            for _ in 0..<max(1, config.maxConcurrentFiles) {
                startNext()
            }
            while inFlight > 0 {
                await group.next()
                inFlight -= 1
                startNext()
            }
        }

        let finalTasks = try await dbPool.read { db in
            try CopyTaskRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }
        let doneTasks = finalTasks.filter { $0.state == .done }
        let failedCount = finalTasks.filter { $0.state == .failed }.count

        try await dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            job.finishedAt = Date()
            job.bytesDone = doneTasks.reduce(Int64(0)) { $0 + $1.sizeBytes }
            job.filesDone = doneTasks.count
            if failedCount == 0 {
                job.state = .completed
            } else {
                job.state = .failed
                job.errorSummary = "\(failedCount) of \(finalTasks.count) files failed"
            }
            try job.update(db)
        }
    }

    // MARK: - Per-task orchestration (runs off the actor, concurrently)

    /// Drives one task through copying/verifying and writes every resulting state
    /// transition to the database. Deliberately `nonisolated`-equivalent (a `static`
    /// function that only closes over `Sendable` values) so `start`'s `TaskGroup` can
    /// run up to `maxConcurrentFiles` of these truly concurrently instead of being
    /// serialized onto the actor's executor.
    private static func runTask(
        _ task: CopyTaskRecord,
        destinations: [CopyDestinationRecord],
        dbPool: DatabasePool,
        config: CopyEngineConfig,
        tracker: ProgressTracker
    ) {
        // 1. DB write BEFORE acting.
        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            t.state = .copying
            try t.update(db)
        }

        let targets = destinations.map { CopyDestinationTarget(destinationId: $0.id, rootPath: $0.rootPath) }
        let outcome = CopyPipeline.copyAndVerify(
            sourcePath: task.sourcePath,
            relativePath: task.relativePath,
            destinations: targets,
            config: config,
            onProgress: { tracker.addBytes($0) }
        )

        defer { tracker.fileCompleted() }

        if let writeFailure = outcome.writeFailure {
            try? dbPool.write { db in
                guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
                t.state = .failed
                t.errorMessage = writeFailure
                try t.update(db)
            }
            return
        }

        // Source fully read and (fanned-out) written; move to verifying and persist
        // the source hash before re-reading destinations.
        try? dbPool.write { db in
            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            t.sourceXXH64 = outcome.sourceHash
            t.state = .verifying
            try t.update(db)
        }

        let allVerified = outcome.destinationResults.allSatisfy { $0.verified }

        try? dbPool.write { db in
            for result in outcome.destinationResults {
                guard var ctd = try CopyTaskDestinationRecord.fetchOne(
                    db,
                    key: ["taskId": task.id, "destinationId": result.destinationId]
                ) else { continue }
                ctd.state = result.verified ? .verified : .failed
                ctd.destXXH64 = result.hash
                try ctd.update(db)
            }

            guard var t = try CopyTaskRecord.fetchOne(db, key: task.id) else { return }
            if allVerified {
                t.state = .done
            } else {
                let failedRoots = outcome.destinationResults.filter { !$0.verified }.map(\.rootPath)
                t.state = .failed
                t.errorMessage = "verification failed at destination(s): \(failedRoots.joined(separator: ", "))"
            }
            try t.update(db)

            // Only a fully-verified task creates fileInstance rows / updates the
            // file's hash — a partially-failed task is a task-level failure, full
            // stop, even if some of its destinations did verify.
            if allVerified, let fileId = t.fileId {
                let now = Date()
                for result in outcome.destinationResults {
                    try FileInstanceRecord(
                        id: UUID().uuidString,
                        fileId: fileId,
                        rootPath: result.rootPath,
                        absolutePath: result.absolutePath,
                        xxh64: result.hash ?? outcome.sourceHash,
                        verifiedAt: now,
                        status: .verified
                    ).insert(db)
                }
                if var file = try FileRecord.fetchOne(db, key: fileId) {
                    file.xxh64 = outcome.sourceHash
                    file.hashedAt = now
                    try file.update(db)
                }
            }
        }
    }
}
