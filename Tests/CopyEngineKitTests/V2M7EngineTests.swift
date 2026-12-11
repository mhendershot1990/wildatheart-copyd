import XCTest
import GRDB
import LibraryKit
@testable import CopyEngineKit

/// V2-M7: queue priority (`CopyEngine.moveScheduledJob`).
final class V2M7EngineTests: XCTestCase {
    // MARK: - Fixtures / helpers (mirrors JobLifecycleTests'/CopyEngineTests' private helpers)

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

    private func job(_ jobId: String, in bundle: LibraryBundle) throws -> CopyJobRecord? {
        try bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
    }

    /// Same `ChunkGate` rendezvous trick `JobLifecycleTests` uses: every
    /// fixture file here is smaller than the configured `chunkSize`, so it
    /// contributes exactly one `onChunk` call during its copy — letting the
    /// test block job A mid-copy deterministically while it starts/reorders
    /// jobs B and C behind it.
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

    /// 3 scheduled jobs, `maxConcurrentJobs: 1` (so B/C stay strictly queued
    /// behind running A regardless of volume disjointness), moving job C
    /// ("#3") to the front of the queue must make it run before job B once A
    /// finishes — verified both via `scheduledQueueOrder()` (the test-only
    /// introspection accessor added alongside `moveScheduledJob`) and via
    /// each job's own `startedAt` timestamp once all three have completed.
    func testMoveScheduledJobReordersQueueAndAffectsRunOrder() async throws {
        let bundle = try makeBundle()
        let gate = ChunkGate(triggerAt: 1)
        let config = CopyEngineConfig(
            chunkSize: 256 * 1024, maxConcurrentFiles: 1, maxConcurrentJobs: 1, onChunk: { gate.onChunk() }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        var jobIds: [String: String] = [:]
        for label in ["A", "B", "C"] {
            let sourceParent = try makeTempDir()
            let layout = try SmallFixture.makeSingleFile(in: sourceParent)
            let dest = try makeTempDir().appendingPathComponent("dest\(label)", isDirectory: true)
            jobIds[label] = try await engine.createJob(
                source: layout.rootURL, destinations: [dest], label: label,
                targetFolderId: LibraryBundle.rootFolderID, mode: .offload
            )
        }
        guard let jobIdA = jobIds["A"], let jobIdB = jobIds["B"], let jobIdC = jobIds["C"] else {
            return XCTFail("job creation failed")
        }

        try await engine.start(jobId: jobIdA)
        await gate.reached.waitAsync() // job A is now blocked mid-copy of its only file.

        try await engine.start(jobId: jobIdB)
        try await engine.start(jobId: jobIdC)

        // B and C are both merely `.scheduled`, queued behind running A.
        XCTAssertEqual(try job(jobIdB, in: bundle)?.state, .scheduled)
        XCTAssertEqual(try job(jobIdC, in: bundle)?.state, .scheduled)
        var queueOrder = await engine.scheduledQueueOrder()
        XCTAssertEqual(queueOrder, [jobIdB, jobIdC])

        // Move C up twice: past B, and then (a no-op, since A is running —
        // not sitting in the queue at all) trying to move past the front.
        await engine.moveScheduledJob(jobId: jobIdC, direction: .up)
        queueOrder = await engine.scheduledQueueOrder()
        XCTAssertEqual(queueOrder, [jobIdC, jobIdB])
        await engine.moveScheduledJob(jobId: jobIdC, direction: .up)
        queueOrder = await engine.scheduledQueueOrder()
        XCTAssertEqual(
            queueOrder, [jobIdC, jobIdB],
            "already at the front of the queue — a second `up` must be a no-op"
        )

        // A job not currently in the queue (id doesn't exist at all) is
        // silently ignored rather than throwing.
        await engine.moveScheduledJob(jobId: "no-such-job", direction: .down)

        gate.release.signal()

        let finalA = try await engine.awaitJob(jobId: jobIdA)
        XCTAssertEqual(finalA, .completed)
        let finalC = try await engine.awaitJob(jobId: jobIdC)
        XCTAssertEqual(finalC, .completed)
        let finalB = try await engine.awaitJob(jobId: jobIdB)
        XCTAssertEqual(finalB, .completed)

        guard let startedC = try job(jobIdC, in: bundle)?.startedAt,
              let startedB = try job(jobIdB, in: bundle)?.startedAt else {
            return XCTFail("missing startedAt")
        }
        XCTAssertLessThan(startedC, startedB, "C, moved to the front of the queue, must run before B")
    }

    /// Moving a job that's currently RUNNING (not merely scheduled) must be
    /// a no-op — `moveScheduledJob` only ever touches `queue`, never
    /// `runningJobIds`.
    func testMoveScheduledJobIsNoOpForARunningJob() async throws {
        let bundle = try makeBundle()
        let gate = ChunkGate(triggerAt: 1)
        let config = CopyEngineConfig(chunkSize: 256 * 1024, maxConcurrentFiles: 1, onChunk: { gate.onChunk() })
        let engine = CopyEngine(bundle: bundle, config: config)

        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.makeSingleFile(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)
        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "running",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )

        try await engine.start(jobId: jobId)
        await gate.reached.waitAsync()

        XCTAssertEqual(try job(jobId, in: bundle)?.state, .running)
        await engine.moveScheduledJob(jobId: jobId, direction: .up) // no-op: not in `queue`.
        let queueOrder = await engine.scheduledQueueOrder()
        XCTAssertEqual(queueOrder, [])

        gate.release.signal()
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)
    }
}
