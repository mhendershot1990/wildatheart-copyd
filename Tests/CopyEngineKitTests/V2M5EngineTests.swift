import XCTest
import GRDB
import LibraryKit
#if canImport(Darwin)
import Darwin
#endif
@testable import CopyEngineKit

/// V2-M5: per-destination independence, the automatic retry policy, and
/// attribute preservation.
final class V2M5EngineTests: XCTestCase {
    // MARK: - Fixtures / helpers (mirrors CopyEngineTests'/JobLifecycleTests' private helpers)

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

    private func tasks(for jobId: String, in bundle: LibraryBundle) throws -> [CopyTaskRecord] {
        try bundle.dbPool.read { db in try CopyTaskRecord.filter(Column("jobId") == jobId).fetchAll(db) }
    }

    private func taskDestinations(taskId: String, in bundle: LibraryBundle) throws -> [CopyTaskDestinationRecord] {
        try bundle.dbPool.read { db in try CopyTaskDestinationRecord.filter(Column("taskId") == taskId).fetchAll(db) }
    }

    private func destinations(for jobId: String, in bundle: LibraryBundle) throws -> [CopyDestinationRecord] {
        try bundle.dbPool.read { db in try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db) }
    }

    private func fileInstances(fileId: String, in bundle: LibraryBundle) throws -> [FileInstanceRecord] {
        try bundle.dbPool.read { db in try FileInstanceRecord.filter(Column("fileId") == fileId).fetchAll(db) }
    }

    // MARK: 1. Per-destination independence

    /// A destination whose every write fails outright (simulated via
    /// `destinationWriteFailureHook`, the simplest way to force this without
    /// actually breaking a directory's permissions) must not drag its sibling
    /// destination down: the sibling still ends up fully verified, gets its
    /// `fileInstance` rows, its `copyDestination.status` settles
    /// `.completed`, and it gets an MHL manifest — even though the TASK
    /// itself (needing ALL destinations) and the JOB overall still end up
    /// `.failed`, and the broken destination gets no MHL at all.
    func testDestinationWriteFailureLeavesSiblingDestinationIndependentlyVerified() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let bundle = try makeBundle()
        let hook: @Sendable (URL) -> Bool = { url in url.path.hasPrefix(dest2.path) }
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(destinationWriteFailureHook: hook))

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest1, dest2], label: "dest-independence",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .failed, "a task is `.done` only once every destination verifies")

        let allTasks = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(allTasks.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(allTasks.allSatisfy { $0.state == .failed })

        let destinationRows = try destinations(for: jobId, in: bundle)
        guard let dest1Row = destinationRows.first(where: { $0.rootPath == dest1.path }),
              let dest2Row = destinationRows.first(where: { $0.rootPath == dest2.path }) else {
            return XCTFail("missing destination rows")
        }
        XCTAssertEqual(dest1Row.status, .completed, "the surviving destination must settle `.completed`")
        XCTAssertEqual(dest2Row.status, .failed)

        for task in allTasks {
            let ctds = try taskDestinations(taskId: task.id, in: bundle)
            let byDest = Dictionary(uniqueKeysWithValues: ctds.map { ($0.destinationId, $0) })
            XCTAssertEqual(byDest[dest1Row.id]?.state, .verified)
            XCTAssertEqual(byDest[dest2Row.id]?.state, .failed)

            guard let fileId = task.fileId else { continue }
            let instances = try fileInstances(fileId: fileId, in: bundle)
            XCTAssertEqual(instances.count, 1, "only the surviving destination gets a fileInstance row")
            XCTAssertEqual(instances.first?.rootPath, dest1.path)
            XCTAssertEqual(instances.first?.status, .verified)
        }

        // MHL is written at the completed destination, even inside an overall
        // `.failed` job — and never at the destination that never came through.
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: dest1.appendingPathComponent("ascmhl").path),
            "MHL must be written at the completed destination even though the job overall failed"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: dest2.appendingPathComponent("ascmhl").path),
            "MHL must never be written at a destination that never verified"
        )
    }

    /// wah-copyd: one file failing (here: corrupted at every destination)
    /// fails the job and both destinations, but each destination still gets
    /// an ASC-MHL generation listing exactly the files it verified — the proof
    /// of the good copies isn't lost. A later retry writes the next
    /// generation with every file.
    func testFailedJobStillWritesMHLForTheVerifiedFiles() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 3)
        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)
        let bad = layout.mediaRelativePaths[1]
        let good = layout.mediaRelativePaths.filter { $0 != bad }

        let bundle = try makeBundle()
        let corruptor = BadFileCorruptor(relativePath: bad)
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(preVerifyHook: { corruptor.hook($0) }))
        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest1, dest2], label: "partial-mhl",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let firstState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(firstState, .failed)
        XCTAssertTrue(try destinations(for: jobId, in: bundle).allSatisfy { $0.status == .failed },
                      "a destination missing a file stays `.failed` even though it gets a manifest")

        for dest in [dest1, dest2] {
            let ascmhl = dest.appendingPathComponent("ascmhl")
            let generation = try MHLReader.readLatestGeneration(ascmhlFolder: ascmhl)
            XCTAssertEqual(generation.entries.map(\.relativePath).sorted(), good,
                           "the generation lists only the verified files at \(dest.lastPathComponent)")
            XCTAssertTrue(generation.entries.allSatisfy { $0.hashes[.xxh64]?.isEmpty == false })
            let files = try FileManager.default.contentsOfDirectory(atPath: ascmhl.path).filter { $0.hasSuffix(".mhl") }
            XCTAssertEqual(files.count, 1)
        }

        // Retry once the file copies cleanly: a second generation lists all three.
        corruptor.enabled = false
        try await engine.retry(jobId: jobId)
        let retriedState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(retriedState, .completed)
        for dest in [dest1, dest2] {
            let ascmhl = dest.appendingPathComponent("ascmhl")
            let generation = try MHLReader.readLatestGeneration(ascmhlFolder: ascmhl)
            XCTAssertEqual(generation.entries.map(\.relativePath).sorted(), layout.mediaRelativePaths)
            let files = try FileManager.default.contentsOfDirectory(atPath: ascmhl.path).filter { $0.hasSuffix(".mhl") }
            XCTAssertEqual(files.count, 2)
        }
    }

    // MARK: 2. Automatic retry policy

    /// Corrupts one destination's write on the FIRST attempt only (via a
    /// hook that fires exactly once for a given file path); with
    /// `maxRetries: 2`, `runJob`'s retry pass must redo the failed task and
    /// let it succeed the second time.
    func testRetryPolicyRecoversWithinMaxRetries() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.makeSingleFile(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)

        let bundle = try makeBundle()
        let corruptedPath = dest.appendingPathComponent(layout.mediaRelativePaths[0]).path
        let corruptor = FirstAttemptOnlyCorruptor(targetPath: corruptedPath)
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(preVerifyHook: { corruptor.hook($0) }))

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "retry",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload, maxRetries: 2
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed, "the retry pass must let the second, uncorrupted attempt succeed")

        let allTasks = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(allTasks.count, 1)
        guard let finishedTask = allTasks.first else { return XCTFail("task missing") }
        XCTAssertEqual(finishedTask.state, .done)
        // One retry pass ran (bumping `attempt` once from its `0` starting
        // value) — this engine's `attempt` counts REDOS, the same convention
        // `resume()` already used pre-M5, not a 1-indexed "which attempt is
        // this" counter.
        XCTAssertEqual(finishedTask.attempt, 1, "exactly one retry pass should have run")

        let ctds = try taskDestinations(taskId: finishedTask.id, in: bundle)
        XCTAssertTrue(ctds.allSatisfy { $0.state == .verified })
        XCTAssertTrue(
            FileManager.default.contentsEqual(atPath: finishedTask.sourcePath, andPath: corruptedPath),
            "the final, uncorrupted destination file must match the source"
        )

        guard let fileId = finishedTask.fileId else { return XCTFail("task has no file") }
        let instances = try fileInstances(fileId: fileId, in: bundle)
        XCTAssertEqual(instances.count, 1, "the earlier failed attempt must not have left behind a stale fileInstance row")
    }

    /// `maxRetries: 1` (the default) is exactly v1/M4 behavior — no
    /// automatic retry at all, so a transient failure stays `.failed`.
    func testMaxRetriesOneNeverRetries() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.makeSingleFile(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)

        let bundle = try makeBundle()
        let corruptedPath = dest.appendingPathComponent(layout.mediaRelativePaths[0]).path
        let corruptor = FirstAttemptOnlyCorruptor(targetPath: corruptedPath)
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(preVerifyHook: { corruptor.hook($0) }))

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "no-retry",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .failed)

        let allTasks = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(allTasks.first?.state, .failed)
        XCTAssertEqual(allTasks.first?.attempt, 0, "no retry pass should have run with the default maxRetries: 1")
    }

    // MARK: 3. Attribute preservation

    /// `.datesPerms` (the default) copies modification date + POSIX
    /// permissions but not xattrs; `.full` additionally copies xattrs.
    func testAttributePreservationDatesPermsAndFull() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.makeSingleFile(in: sourceParent)
        let sourcePath = layout.rootURL.appendingPathComponent(layout.mediaRelativePaths[0]).path

        let distinctiveModDate = Date(timeIntervalSince1970: 1_234_567_000)
        try FileManager.default.setAttributes(
            [.modificationDate: distinctiveModDate, .posixPermissions: 0o741],
            ofItemAtPath: sourcePath
        )
        Self.setTestXattr(at: sourcePath, value: "hello-xattr")

        let destDatesPerms = try makeTempDir().appendingPathComponent("datesPerms", isDirectory: true)
        let bundleA = try makeBundle()
        let engineA = CopyEngine(bundle: bundleA)
        let jobA = try await engineA.createJob(
            source: layout.rootURL, destinations: [destDatesPerms], label: "datesPerms",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload, preserveAttributes: .datesPerms
        )
        try await engineA.start(jobId: jobA)
        let finalState_jobA = try await engineA.awaitJob(jobId: jobA)
        XCTAssertEqual(finalState_jobA, .completed)

        let datesPermsPath = destDatesPerms.appendingPathComponent(layout.mediaRelativePaths[0]).path
        let datesPermsAttrs = try FileManager.default.attributesOfItem(atPath: datesPermsPath)
        let copiedModDate = datesPermsAttrs[.modificationDate] as? Date
        XCTAssertEqual(
            copiedModDate.map { Int($0.timeIntervalSince1970) }, Int(distinctiveModDate.timeIntervalSince1970),
            "`.datesPerms` must copy the source's modification date"
        )
        XCTAssertEqual(
            (datesPermsAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o741,
            "`.datesPerms` must copy the source's POSIX permissions"
        )
        XCTAssertNil(Self.getTestXattr(at: datesPermsPath), "`.datesPerms` must NOT copy xattrs")

        let destFull = try makeTempDir().appendingPathComponent("full", isDirectory: true)
        let bundleB = try makeBundle()
        let engineB = CopyEngine(bundle: bundleB)
        let jobB = try await engineB.createJob(
            source: layout.rootURL, destinations: [destFull], label: "full",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload, preserveAttributes: .full
        )
        try await engineB.start(jobId: jobB)
        let finalState_jobB = try await engineB.awaitJob(jobId: jobB)
        XCTAssertEqual(finalState_jobB, .completed)

        let fullPath = destFull.appendingPathComponent(layout.mediaRelativePaths[0]).path
        XCTAssertEqual(Self.getTestXattr(at: fullPath), "hello-xattr", "`.full` must copy xattrs")
    }

    /// `.none` copies bytes only — no attribute preservation attempted at
    /// all (distinct from `.datesPerms` merely failing to match).
    func testAttributePreservationNoneCopiesNothing() async throws {
        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.makeSingleFile(in: sourceParent)
        let sourcePath = layout.rootURL.appendingPathComponent(layout.mediaRelativePaths[0]).path
        let distinctiveModDate = Date(timeIntervalSince1970: 1_234_567_000)
        try FileManager.default.setAttributes([.modificationDate: distinctiveModDate], ofItemAtPath: sourcePath)

        let dest = try makeTempDir().appendingPathComponent("none", isDirectory: true)
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)
        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "none",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload, preserveAttributes: .none
        )
        try await engine.start(jobId: jobId)
        let finalState_jobId = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState_jobId, .completed)

        let destPath = dest.appendingPathComponent(layout.mediaRelativePaths[0]).path
        let destModDate = try FileManager.default.attributesOfItem(atPath: destPath)[.modificationDate] as? Date
        XCTAssertNotEqual(
            destModDate.map { Int($0.timeIntervalSince1970) }, Int(distinctiveModDate.timeIntervalSince1970),
            "`.none` must leave the destination's own (copy-time) modification date untouched"
        )
    }

    // MARK: - Test-only helpers

    /// Fires `preVerifyHook`'s corruption exactly once for a given final
    /// file path — the first attempt sees a corrupted destination (and so
    /// fails verification); every subsequent attempt (a retry) sees the file
    /// untouched.
    private final class FirstAttemptOnlyCorruptor: @unchecked Sendable {
        private let lock = NSLock()
        private var alreadyFired = false
        private let targetPath: String

        init(targetPath: String) {
            self.targetPath = targetPath
        }

        func hook(_ url: URL) {
            guard url.path == targetPath else { return }
            lock.lock()
            let shouldCorrupt = !alreadyFired
            alreadyFired = true
            lock.unlock()
            guard shouldCorrupt else { return }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            try? handle.seek(toOffset: 0)
            handle.write(Data([0xFF]))
        }
    }

    /// Corrupts one card file at every destination while `enabled`.
    private final class BadFileCorruptor: @unchecked Sendable {
        private let lock = NSLock()
        private var isEnabled = true
        private let relativePath: String

        init(relativePath: String) {
            self.relativePath = relativePath
        }

        var enabled: Bool {
            get { lock.withLock { isEnabled } }
            set { lock.withLock { isEnabled = newValue } }
        }

        func hook(_ url: URL) {
            guard enabled, url.path.hasSuffix("/" + relativePath),
                  let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            try? handle.seek(toOffset: 0)
            handle.write(Data([0xFF]))
        }
    }

    private static let testXattrName = "com.offload.test"

    private static func setTestXattr(at path: String, value: String) {
        value.withCString { cValue in
            _ = setxattr(path, testXattrName, cValue, strlen(cValue), 0, 0)
        }
    }

    private static func getTestXattr(at path: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: 256)
        let size = getxattr(path, testXattrName, &buffer, buffer.count, 0, 0)
        guard size > 0 else { return nil }
        return String(bytes: buffer[0..<size], encoding: .utf8)
    }
}
