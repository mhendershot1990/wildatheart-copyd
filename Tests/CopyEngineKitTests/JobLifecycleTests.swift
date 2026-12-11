import XCTest
import GRDB
import LibraryKit
@testable import CopyEngineKit

/// M4: pause/resume/cancel, crash recovery, and the serial job queue.
///
/// All four tests use the same trick to land a pause/cancel/queue-check
/// deterministically instead of racing against real copy speed: every fixture file
/// here is smaller than the configured `chunkSize`, so each file contributes exactly
/// one `onChunk` call during copy and one more per destination during verify (1 copy
/// + N destinations = 1 + N calls per file, in task-processing order, with
/// `maxConcurrentFiles: 1` so calls from different files never interleave). A
/// `ChunkGate` counts total `onChunk` calls across the whole job and blocks the
/// *first* call it sees hit a chosen count, letting the test call `pause`/`cancel`
/// (or, for the queue test, just inspect state) while that call's file is
/// indisputably still in flight.
final class JobLifecycleTests: XCTestCase {
    // MARK: - Fixtures / helpers (mirrors CopyEngineTests' private helpers)

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeBundle() throws -> LibraryBundle {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("offloadlib")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try LibraryBundle.create(at: url)
    }

    private func findCopyingFiles(under root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        var found: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "copying" {
            found.append(url)
        }
        return found
    }

    private func job(_ jobId: String, in bundle: LibraryBundle) throws -> CopyJobRecord? {
        try bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
    }

    private func tasks(for jobId: String, in bundle: LibraryBundle) throws -> [CopyTaskRecord] {
        try bundle.dbPool.read { db in
            try CopyTaskRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }
    }

    private func taskDestinations(taskId: String, in bundle: LibraryBundle) throws -> [CopyTaskDestinationRecord] {
        try bundle.dbPool.read { db in
            try CopyTaskDestinationRecord.filter(Column("taskId") == taskId).fetchAll(db)
        }
    }

    private func destinations(for jobId: String, in bundle: LibraryBundle) throws -> [CopyDestinationRecord] {
        try bundle.dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }
    }

    /// Counts `onChunk` calls across a whole job and blocks the call at `triggerAt`
    /// (1-indexed) until the test signals `release`, firing exactly once ever.
    private final class ChunkGate: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var didFire = false
        private let triggerAt: Int
        let reached = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        init(triggerAt: Int) {
            self.triggerAt = triggerAt
        }

        func onChunk() {
            lock.lock()
            count += 1
            let shouldFire = !didFire && count == triggerAt
            if shouldFire { didFire = true }
            lock.unlock()
            if shouldFire {
                reached.signal()
                release.wait()
            }
        }
    }

    private func assertByteIdentical(_ task: CopyTaskRecord, destinationRoots: [URL]) {
        for root in destinationRoots {
            let path = root.appendingPathComponent(task.relativePath).path
            XCTAssertTrue(
                FileManager.default.contentsEqual(atPath: task.sourcePath, andPath: path),
                "\(path) differs from source for \(task.relativePath)"
            )
        }
    }

    // MARK: 1. Pause then resume

    func testPauseThenResumeCompletesWithoutRedoingDoneFiles() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let bundle = try makeBundle()
        let gate = ChunkGate(triggerAt: 4) // 1st file's 3 calls (copy+2 verifies), then 2nd file's copy call.
        let config = CopyEngineConfig(chunkSize: 256 * 1024, maxConcurrentFiles: 1, onChunk: { gate.onChunk() })
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1, dest2],
            label: "pause-resume",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )

        try await engine.start(jobId: jobId)
        await gate.reached.waitAsync()

        let pauseTask = Task { await engine.pause(jobId: jobId) }
        gate.release.signal()
        await pauseTask.value

        guard let pausedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(pausedJob.state, .paused)

        XCTAssertTrue(findCopyingFiles(under: dest1).isEmpty, "no .copying partials must survive a pause")
        XCTAssertTrue(findCopyingFiles(under: dest2).isEmpty)

        let tasksAfterPause = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(tasksAfterPause.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(
            tasksAfterPause.allSatisfy { $0.state == .pending || $0.state == .done },
            "no task may be left `.copying`/`.verifying` after a pause"
        )

        let doneBeforeResume = tasksAfterPause.filter { $0.state == .done }
        let pendingBeforeResume = tasksAfterPause.filter { $0.state == .pending }
        XCTAssertEqual(doneBeforeResume.count, 1, "exactly the first file should have finished before the gate tripped")
        XCTAssertEqual(pendingBeforeResume.count, 2)

        for task in pendingBeforeResume {
            let ctds = try taskDestinations(taskId: task.id, in: bundle)
            XCTAssertTrue(
                ctds.allSatisfy { $0.state == .pending },
                "an interrupted task's destinations must be reset to pending"
            )
        }

        // Record the already-done file's destination mtimes so we can prove resume
        // doesn't redo it.
        var mtimesBefore: [String: Date] = [:]
        for task in doneBeforeResume {
            for root in [dest1, dest2] {
                let path = root.appendingPathComponent(task.relativePath).path
                mtimesBefore[path] = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
            }
        }
        let attemptsBeforeResume = Dictionary(uniqueKeysWithValues: pendingBeforeResume.map { ($0.id, $0.attempt) })

        try await engine.resume(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)

        guard let finishedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertNil(finishedJob.errorSummary)
        XCTAssertEqual(finishedJob.filesDone, layout.mediaRelativePaths.count)

        for (path, mtime) in mtimesBefore {
            let after = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
            XCTAssertEqual(after, mtime, "a previously-done file must not be rewritten on resume: \(path)")
        }

        let finalTasks = try tasks(for: jobId, in: bundle)
        XCTAssertTrue(finalTasks.allSatisfy { $0.state == .done })
        for task in finalTasks {
            assertByteIdentical(task, destinationRoots: [dest1, dest2])
            let ctds = try taskDestinations(taskId: task.id, in: bundle)
            XCTAssertTrue(ctds.allSatisfy { $0.state == .verified })
            // Pending (interrupted) tasks were re-run as-is, not bumped like a
            // `failed` retry would be.
            if let attemptBefore = attemptsBeforeResume[task.id] {
                XCTAssertEqual(task.attempt, attemptBefore, "a merely-interrupted task's attempt count must not change")
            }
        }
    }

    // MARK: 2. Cancel

    func testCancelMidCopyThenQueueAcceptsNewJob() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let bundle = try makeBundle()
        let gate = ChunkGate(triggerAt: 4)
        let config = CopyEngineConfig(chunkSize: 256 * 1024, maxConcurrentFiles: 1, onChunk: { gate.onChunk() })
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1, dest2],
            label: "cancel",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )

        try await engine.start(jobId: jobId)
        await gate.reached.waitAsync()

        let cancelTask = Task { await engine.cancel(jobId: jobId) }
        gate.release.signal()
        await cancelTask.value

        guard let cancelledJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(cancelledJob.state, .cancelled)

        XCTAssertTrue(findCopyingFiles(under: dest1).isEmpty)
        XCTAssertTrue(findCopyingFiles(under: dest2).isEmpty)

        let cancelledTasks = try tasks(for: jobId, in: bundle)
        XCTAssertTrue(cancelledTasks.allSatisfy { $0.state == .pending || $0.state == .done })
        XCTAssertTrue(cancelledTasks.contains { $0.state == .done })
        XCTAssertTrue(cancelledTasks.contains { $0.state == .pending })

        // The queue must not be wedged: a fresh job on the same engine still runs.
        let secondSourceParent = try makeTempDir()
        let secondLayout = try SmallFixture.makeSingleFile(in: secondSourceParent)
        let secondDest = try makeTempDir().appendingPathComponent("dest3", isDirectory: true)

        let secondJobId = try await engine.createJob(
            source: secondLayout.rootURL,
            destinations: [secondDest],
            label: "after-cancel",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )
        try await engine.start(jobId: secondJobId)
        let secondState = try await engine.awaitJob(jobId: secondJobId)
        XCTAssertEqual(secondState, .completed)
    }

    // MARK: 3. Crash recovery

    func testRecoverInterruptedJobsAfterSimulatedCrash() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)

        let bundle = try makeBundle()
        let gate = ChunkGate(triggerAt: 3) // 1st file's 2 calls (copy+1 verify), then 2nd file's copy call.
        // V2-M8: pinned to `.perFile` — this test's single destination and
        // triggerAt land the gate on file 2's LAST (only) chunk, right before
        // EOF; under the new default `.perJob` (a cheap `fsync` instead of
        // `F_FULLFSYNC` per file), that file can finish racing ahead of the
        // `pause()` `Task` below actually landing its stop flag, since there's
        // no other destination's work to add margin. `.perFile`'s slower,
        // real per-file flush is exactly the timing margin this test's
        // rendezvous already relied on (implicitly, via the pre-M8 default) —
        // pinning it keeps the test deterministic without changing what it
        // asserts.
        let config = CopyEngineConfig(
            chunkSize: 256 * 1024, maxConcurrentFiles: 1, syncPolicy: .perFile, onChunk: { gate.onChunk() }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1],
            label: "crash",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )

        try await engine.start(jobId: jobId)
        await gate.reached.waitAsync()

        let pauseTask = Task { await engine.pause(jobId: jobId) }
        gate.release.signal()
        await pauseTask.value

        guard let pausedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(pausedJob.state, .paused)

        let pendingTasks = try tasks(for: jobId, in: bundle).filter { $0.state == .pending }
        XCTAssertGreaterThanOrEqual(pendingTasks.count, 2, "need at least 2 pending tasks to simulate as mid-flight")
        let simulatedMidFlightIds = Array(pendingTasks.prefix(2)).map(\.id)

        // Simulate an unclean process exit: force the job back to `.running`, force
        // a couple of its `.pending` tasks to look like they were mid-copy, and drop
        // a stray `.copying` temp under the destination root — exactly what a real
        // crash mid-copy would leave behind.
        try await bundle.dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            job.state = .running
            try job.update(db)

            for taskId in simulatedMidFlightIds {
                guard var task = try CopyTaskRecord.fetchOne(db, key: taskId) else { continue }
                task.state = .copying
                try task.update(db)
            }
        }
        let strayFile = dest1.appendingPathComponent("stray.mov.copying")
        try Data("leftover from a crashed process".utf8).write(to: strayFile)

        // Fresh engine over the same bundle — simulates relaunching the app.
        let recoveryEngine = CopyEngine(bundle: bundle)
        let recoveredIds = try await recoveryEngine.recoverInterruptedJobs()
        XCTAssertEqual(recoveredIds, [jobId])

        guard let recoveredJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(recoveredJob.state, .paused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: strayFile.path), "stray .copying file must be deleted")

        let recoveredTasks = try tasks(for: jobId, in: bundle)
        for taskId in simulatedMidFlightIds {
            guard let task = recoveredTasks.first(where: { $0.id == taskId }) else {
                return XCTFail("task vanished")
            }
            XCTAssertEqual(task.state, .pending, "a task stuck `.copying` at crash time must reset to pending")
            let ctds = try taskDestinations(taskId: taskId, in: bundle)
            XCTAssertTrue(ctds.allSatisfy { $0.state == .pending })
        }
        XCTAssertTrue(recoveredTasks.allSatisfy { $0.state == .pending || $0.state == .done })

        try await recoveryEngine.resume(jobId: jobId)
        let finalState = try await recoveryEngine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)

        let finalTasks = try tasks(for: jobId, in: bundle)
        XCTAssertTrue(finalTasks.allSatisfy { $0.state == .done })
        for task in finalTasks {
            assertByteIdentical(task, destinationRoots: [dest1])
        }
    }

    // MARK: 3b. Crash recovery while a pause/cancel was mid-flight (`.suspended`)

    /// `requestStop` writes the transitional `.suspended` state before it even sets
    /// the stop flag (see `CopyEngine.requestStop`), so a crash during that window
    /// leaves the job in `.suspended`, not `.running` — `recoverInterruptedJobs` must
    /// treat that the same way as a job stuck `.running`, or it's stranded forever.
    func testRecoverInterruptedJobsLeftSuspendedByAMidFlightPauseOrCancel() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)

        let bundle = try makeBundle()
        let gate = ChunkGate(triggerAt: 3)
        // V2-M8: pinned to `.perFile` — see the identical note in
        // `testRecoverInterruptedJobsAfterSimulatedCrash` just above; same
        // single-destination/triggerAt shape, same timing-margin reason.
        let config = CopyEngineConfig(
            chunkSize: 256 * 1024, maxConcurrentFiles: 1, syncPolicy: .perFile, onChunk: { gate.onChunk() }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1],
            label: "crash-while-suspended",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )

        try await engine.start(jobId: jobId)
        await gate.reached.waitAsync()

        let pauseTask = Task { await engine.pause(jobId: jobId) }
        gate.release.signal()
        await pauseTask.value

        guard let pausedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(pausedJob.state, .paused)

        let pendingTasks = try tasks(for: jobId, in: bundle).filter { $0.state == .pending }
        XCTAssertGreaterThanOrEqual(pendingTasks.count, 2, "need at least 2 pending tasks to simulate as mid-flight")
        let simulatedMidFlightIds = Array(pendingTasks.prefix(2)).map(\.id)

        // Simulate a crash that happened while a pause/cancel was still mid-flight:
        // the job is left `.suspended` (the transitional state `requestStop` writes
        // before setting the stop flag), never reaching its final `.paused` row. A
        // couple of tasks are forced to look mid-copy, and a stray `.copying` temp
        // is dropped under the destination root, exactly as in the `.running` case.
        try await bundle.dbPool.write { db in
            guard var job = try CopyJobRecord.fetchOne(db, key: jobId) else { return }
            job.state = .suspended
            try job.update(db)

            for taskId in simulatedMidFlightIds {
                guard var task = try CopyTaskRecord.fetchOne(db, key: taskId) else { continue }
                task.state = .copying
                try task.update(db)
            }
        }
        let strayFile = dest1.appendingPathComponent("stray.mov.copying")
        try Data("leftover from a crash mid-pause".utf8).write(to: strayFile)

        // Fresh engine over the same bundle — simulates relaunching the app.
        let recoveryEngine = CopyEngine(bundle: bundle)
        let recoveredIds = try await recoveryEngine.recoverInterruptedJobs()
        XCTAssertEqual(recoveredIds, [jobId], "a job left `.suspended` by a crash must still be recovered")

        guard let recoveredJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(recoveredJob.state, .paused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: strayFile.path), "stray .copying file must be deleted")

        let recoveredTasks = try tasks(for: jobId, in: bundle)
        for taskId in simulatedMidFlightIds {
            guard let task = recoveredTasks.first(where: { $0.id == taskId }) else {
                return XCTFail("task vanished")
            }
            XCTAssertEqual(task.state, .pending, "a task stuck `.copying` at crash time must reset to pending")
            let ctds = try taskDestinations(taskId: taskId, in: bundle)
            XCTAssertTrue(ctds.allSatisfy { $0.state == .pending })
        }
        XCTAssertTrue(recoveredTasks.allSatisfy { $0.state == .pending || $0.state == .done })

        try await recoveryEngine.resume(jobId: jobId)
        let finalState = try await recoveryEngine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)

        let finalTasks = try tasks(for: jobId, in: bundle)
        XCTAssertTrue(finalTasks.allSatisfy { $0.state == .done })
        for task in finalTasks {
            assertByteIdentical(task, destinationRoots: [dest1])
        }
    }

    // MARK: 4b. Milestone 8 — suspend for volume loss, then resume

    /// Mirrors `testPauseThenResumeCompletesWithoutRedoingDoneFiles` exactly,
    /// substituting `suspendForVolumeLoss` for `pause` and asserting `.suspended`
    /// instead of `.paused` — the whole point of M8's engine change is that this
    /// is `pause`'s sibling with a different terminal label, not new machinery,
    /// so the same coordination trick (a `ChunkGate` landing the call mid-file)
    /// and the same assertions apply.
    func testSuspendForVolumeLossMidCopyThenResumeCompletes() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let bundle = try makeBundle()
        let gate = ChunkGate(triggerAt: 4) // 1st file's 3 calls (copy+2 verifies), then 2nd file's copy call.
        let config = CopyEngineConfig(chunkSize: 256 * 1024, maxConcurrentFiles: 1, onChunk: { gate.onChunk() })
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1, dest2],
            label: "volume-loss",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )

        try await engine.start(jobId: jobId)
        await gate.reached.waitAsync()

        let suspendTask = Task { await engine.suspendForVolumeLoss(jobId: jobId) }
        gate.release.signal()
        await suspendTask.value

        guard let suspendedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(suspendedJob.state, .suspended)

        XCTAssertTrue(findCopyingFiles(under: dest1).isEmpty, "no .copying partials must survive a volume-loss suspend")
        XCTAssertTrue(findCopyingFiles(under: dest2).isEmpty)

        let tasksAfterSuspend = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(tasksAfterSuspend.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(
            tasksAfterSuspend.allSatisfy { $0.state == .pending || $0.state == .done },
            "no task may be left `.copying`/`.verifying` after a volume-loss suspend"
        )
        XCTAssertTrue(tasksAfterSuspend.contains { $0.state == .done }, "the first file should have finished before the gate tripped")
        XCTAssertTrue(tasksAfterSuspend.contains { $0.state == .pending })

        for task in tasksAfterSuspend where task.state == .pending {
            let ctds = try taskDestinations(taskId: task.id, in: bundle)
            XCTAssertTrue(
                ctds.allSatisfy { $0.state == .pending },
                "an interrupted task's destinations must be reset to pending"
            )
        }

        try await engine.resume(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)

        guard let finishedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertNil(finishedJob.errorSummary)
        XCTAssertEqual(finishedJob.filesDone, layout.mediaRelativePaths.count)

        let finalTasks = try tasks(for: jobId, in: bundle)
        XCTAssertTrue(finalTasks.allSatisfy { $0.state == .done })
        for task in finalTasks {
            assertByteIdentical(task, destinationRoots: [dest1, dest2])
            let ctds = try taskDestinations(taskId: task.id, in: bundle)
            XCTAssertTrue(ctds.allSatisfy { $0.state == .verified })
        }
    }

    // MARK: 4. Serial queue

    func testSecondJobStaysScheduledWhileFirstRuns() async throws {
        let sourceParentA = try makeTempDir()
        let layoutA = try SmallFixture.makeSingleFile(in: sourceParentA)
        let destA = try makeTempDir().appendingPathComponent("destA", isDirectory: true)

        let sourceParentB = try makeTempDir()
        let layoutB = try SmallFixture.makeSingleFile(in: sourceParentB)
        let destB = try makeTempDir().appendingPathComponent("destB", isDirectory: true)

        let bundle = try makeBundle()
        // Fires exactly once, ever — job A's only chunk. By the time job B (if it
        // were running) reached its own first chunk, this gate has already fired
        // and become a no-op, so B is never at risk of tripping it instead.
        let gate = ChunkGate(triggerAt: 1)
        let config = CopyEngineConfig(chunkSize: 256 * 1024, maxConcurrentFiles: 1, onChunk: { gate.onChunk() })
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobIdA = try await engine.createJob(
            source: layoutA.rootURL, destinations: [destA],
            label: "A", targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        let jobIdB = try await engine.createJob(
            source: layoutB.rootURL, destinations: [destB],
            label: "B", targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )

        try await engine.start(jobId: jobIdA)
        try await engine.start(jobId: jobIdB)

        await gate.reached.waitAsync() // job A is now blocked mid-copy of its only file.

        guard let jobARunning = try job(jobIdA, in: bundle) else { return XCTFail("job A vanished") }
        XCTAssertEqual(jobARunning.state, .running)
        guard let jobBScheduled = try job(jobIdB, in: bundle) else { return XCTFail("job B vanished") }
        XCTAssertEqual(jobBScheduled.state, .scheduled, "job B must not start while job A is still running")

        gate.release.signal()

        let finalStateA = try await engine.awaitJob(jobId: jobIdA)
        XCTAssertEqual(finalStateA, .completed)
        let finalStateB = try await engine.awaitJob(jobId: jobIdB)
        XCTAssertEqual(finalStateB, .completed)

        for (jobId, dest) in [(jobIdA, destA), (jobIdB, destB)] {
            let finishedTasks = try tasks(for: jobId, in: bundle)
            XCTAssertTrue(finishedTasks.allSatisfy { $0.state == .done })
            for task in finishedTasks {
                assertByteIdentical(task, destinationRoots: [dest])
            }
        }
    }

    // MARK: 5. V2-M5 — parallel jobs on disjoint volumes

    /// Rendezvous probe for the three tests below: `onChunk` blocks the
    /// caller until either a SECOND concurrent caller arrives (proving two
    /// jobs are genuinely mid-copy at once) or a short timeout elapses
    /// (proving they never overlapped). `maxConcurrent` records the largest
    /// number of callers ever blocked here at once.
    private final class ConcurrencyProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var arrived = 0
        private(set) var maxConcurrent = 0
        private let bothArrived = DispatchSemaphore(value: 0)

        func onChunk() {
            lock.lock()
            arrived += 1
            maxConcurrent = max(maxConcurrent, arrived)
            let isSecondArrival = arrived == 2
            lock.unlock()

            if isSecondArrival {
                // Wakes both this caller's own upcoming wait and the first
                // caller's already-blocked one.
                bothArrived.signal()
                bothArrived.signal()
            }
            _ = bothArrived.wait(timeout: .now() + 0.5)

            lock.lock()
            arrived -= 1
            lock.unlock()
        }
    }

    /// Two `.index` jobs (no destinations — the volume set is just each
    /// job's own source) whose sources are mapped to distinct synthetic
    /// volume ids via `volumeIdentityOverride` (real temp directories all sit
    /// on the same boot volume, which would defeat this test if left to the
    /// real UUID lookup) must be allowed to run at once.
    func testTwoJobsWithDisjointVolumesRunConcurrently() async throws {
        let sourceParentA = try makeTempDir()
        let layoutA = try SmallFixture.makeSingleFile(in: sourceParentA)
        let sourceParentB = try makeTempDir()
        let layoutB = try SmallFixture.makeSingleFile(in: sourceParentB)

        let bundle = try makeBundle()
        let probe = ConcurrencyProbe()
        let config = CopyEngineConfig(
            chunkSize: 256 * 1024, maxConcurrentFiles: 1, maxConcurrentJobs: 2,
            volumeIdentityOverride: { path in path }, // every distinct root path is its own volume
            onChunk: { probe.onChunk() }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobIdA = try await engine.createJob(
            source: layoutA.rootURL, destinations: [], label: "A", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )
        let jobIdB = try await engine.createJob(
            source: layoutB.rootURL, destinations: [], label: "B", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )

        try await engine.start(jobId: jobIdA)
        try await engine.start(jobId: jobIdB)

        let finalState_jobIdA = try await engine.awaitJob(jobId: jobIdA)
        XCTAssertEqual(finalState_jobIdA, .completed)
        let finalState_jobIdB = try await engine.awaitJob(jobId: jobIdB)
        XCTAssertEqual(finalState_jobIdB, .completed)
        XCTAssertEqual(probe.maxConcurrent, 2, "disjoint volume sets must let both jobs run at once")
    }

    /// The same two jobs, but `volumeIdentityOverride` maps every root to the
    /// SAME synthetic volume — they must never run concurrently, even though
    /// `maxConcurrentJobs` (3) would otherwise allow it.
    func testTwoJobsSharingAVolumeStaySerialEvenWithRoomToSpare() async throws {
        let sourceParentA = try makeTempDir()
        let layoutA = try SmallFixture.makeSingleFile(in: sourceParentA)
        let sourceParentB = try makeTempDir()
        let layoutB = try SmallFixture.makeSingleFile(in: sourceParentB)

        let bundle = try makeBundle()
        let probe = ConcurrencyProbe()
        let config = CopyEngineConfig(
            chunkSize: 256 * 1024, maxConcurrentFiles: 1, maxConcurrentJobs: 3,
            volumeIdentityOverride: { _ in "shared-volume" },
            onChunk: { probe.onChunk() }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobIdA = try await engine.createJob(
            source: layoutA.rootURL, destinations: [], label: "A", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )
        let jobIdB = try await engine.createJob(
            source: layoutB.rootURL, destinations: [], label: "B", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )

        try await engine.start(jobId: jobIdA)
        try await engine.start(jobId: jobIdB)

        let finalState_jobIdA = try await engine.awaitJob(jobId: jobIdA)
        XCTAssertEqual(finalState_jobIdA, .completed)
        let finalState_jobIdB = try await engine.awaitJob(jobId: jobIdB)
        XCTAssertEqual(finalState_jobIdB, .completed)
        XCTAssertEqual(probe.maxConcurrent, 1, "a shared volume must force serialization regardless of maxConcurrentJobs")
    }

    /// `maxConcurrentJobs: 1` must exactly reproduce v1/M4's strictly serial
    /// queue even when the two jobs' volumes ARE disjoint.
    func testMaxConcurrentJobsOneForcesSerialRegardlessOfDisjointVolumes() async throws {
        let sourceParentA = try makeTempDir()
        let layoutA = try SmallFixture.makeSingleFile(in: sourceParentA)
        let sourceParentB = try makeTempDir()
        let layoutB = try SmallFixture.makeSingleFile(in: sourceParentB)

        let bundle = try makeBundle()
        let probe = ConcurrencyProbe()
        let config = CopyEngineConfig(
            chunkSize: 256 * 1024, maxConcurrentFiles: 1, maxConcurrentJobs: 1,
            volumeIdentityOverride: { path in path },
            onChunk: { probe.onChunk() }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let jobIdA = try await engine.createJob(
            source: layoutA.rootURL, destinations: [], label: "A", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )
        let jobIdB = try await engine.createJob(
            source: layoutB.rootURL, destinations: [], label: "B", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )

        try await engine.start(jobId: jobIdA)
        try await engine.start(jobId: jobIdB)

        let finalState_jobIdA = try await engine.awaitJob(jobId: jobIdA)
        XCTAssertEqual(finalState_jobIdA, .completed)
        let finalState_jobIdB = try await engine.awaitJob(jobId: jobIdB)
        XCTAssertEqual(finalState_jobIdB, .completed)
        XCTAssertEqual(probe.maxConcurrent, 1, "maxConcurrentJobs: 1 must reproduce v1's strictly serial queue")
    }
}
