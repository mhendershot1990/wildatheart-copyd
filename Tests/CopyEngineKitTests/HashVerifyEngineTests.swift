import XCTest
import GRDB
import LibraryKit
@testable import CopyEngineKit

/// V2-M3: `CopyEngine`/`CopyPipeline` integration coverage for multi-algorithm
/// hashing, paranoid verify mode, and verify-only jobs.
final class HashVerifyEngineTests: XCTestCase {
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

    private func job(_ jobId: String, in bundle: LibraryBundle) throws -> CopyJobRecord? {
        try bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
    }

    private func tasks(for jobId: String, in bundle: LibraryBundle) throws -> [CopyTaskRecord] {
        try bundle.dbPool.read { db in
            try CopyTaskRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }
    }

    private func files(assetId: String, in bundle: LibraryBundle) throws -> [FileRecord] {
        try bundle.dbPool.read { db in
            try FileRecord.filter(Column("assetId") == assetId).fetchAll(db)
        }
    }

    private func fileHashes(fileId: String, in bundle: LibraryBundle) throws -> [FileHashRecord] {
        try bundle.dbPool.read { db in
            try FileHashRecord.filter(Column("fileId") == fileId).fetchAll(db)
        }
    }

    private func fileInstances(fileId: String, in bundle: LibraryBundle) throws -> [FileInstanceRecord] {
        try bundle.dbPool.read { db in
            try FileInstanceRecord.filter(Column("fileId") == fileId).fetchAll(db)
        }
    }

    /// Runs `/sbin/md5 -q <path>` and returns the lowercase hex digest it
    /// prints. Simplest-correct cross-check against a second, independent
    /// implementation (the macOS system tool) rather than only re-deriving
    /// the digest with our own `StreamingMD5` — spawning a process from a
    /// test is fine for this one-off verification. Noted per the milestone.
    private func md5CLI(_ path: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/md5")
        process.arguments = ["-q", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: 1. Multi-algorithm offload

    /// Offloading with `[.xxh64, .md5, .c4]` must: write a `fileHash` row for
    /// every one of the three algorithms on every file, persist `extraHashes`
    /// JSON (md5 + c4, not xxh64 — that already has its own column) on both
    /// `copyTask` and `fileInstance`, and every value must be independently
    /// reproducible — md5 cross-checked against the `md5` CLI tool, c4
    /// cross-checked against a fresh `StreamingC4` re-read of the actual
    /// destination bytes on disk.
    func testOffloadWithMultiAlgoHashesPersistsFileHashRowsAndExtraHashes() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest],
            label: "multi-algo",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload,
            hashAlgos: [.xxh64, .md5, .c4]
        )
        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)

        guard let finishedJob = try job(jobId, in: bundle), let assetId = finishedJob.assetId else {
            return XCTFail("job/asset missing")
        }
        XCTAssertEqual(finishedJob.state, .completed)
        XCTAssertEqual(finishedJob.hashAlgos, "xxh64,md5,c4")

        let allTasks = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(allTasks.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(allTasks.allSatisfy { $0.state == .done })

        for task in allTasks {
            guard let extraJSON = task.extraHashes else {
                return XCTFail("task \(task.relativePath) missing extraHashes")
            }
            let extras = ExtraHashesJSON.decode(extraJSON)
            XCTAssertNotNil(extras[.md5], "task \(task.relativePath) missing md5 in extraHashes")
            XCTAssertNotNil(extras[.c4], "task \(task.relativePath) missing c4 in extraHashes")
            XCTAssertNil(extras[.xxh64], "extraHashes must not duplicate xxh64 — it has its own column")

            guard let fileId = task.fileId else { return XCTFail("task has no fileId") }
            let hashRows = try fileHashes(fileId: fileId, in: bundle)
            let byAlgo = Dictionary(uniqueKeysWithValues: hashRows.map { ($0.algo, $0.value) })
            XCTAssertEqual(byAlgo["xxh64"], task.sourceXXH64)
            XCTAssertEqual(byAlgo["md5"], extras[.md5])
            XCTAssertEqual(byAlgo["c4"], extras[.c4])

            let instances = try fileInstances(fileId: fileId, in: bundle)
            XCTAssertEqual(instances.count, 1)
            guard let instance = instances.first, let instanceExtrasJSON = instance.extraHashes else {
                return XCTFail("fileInstance for \(task.relativePath) missing extraHashes")
            }
            let instanceExtras = ExtraHashesJSON.decode(instanceExtrasJSON)
            XCTAssertEqual(instanceExtras[.md5], extras[.md5])
            XCTAssertEqual(instanceExtras[.c4], extras[.c4])

            // Cross-check md5 against the system `md5` CLI on the actual
            // destination file bytes.
            let cliMD5 = try md5CLI(instance.absolutePath)
            XCTAssertEqual(cliMD5, extras[.md5], "md5 mismatch vs CLI for \(task.relativePath)")

            // Cross-check c4 against a fresh independent re-read.
            guard let handle = FileHandle(forReadingAtPath: instance.absolutePath) else {
                return XCTFail("could not reopen \(instance.absolutePath)")
            }
            defer { try? handle.close() }
            let c4 = StreamingC4()
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                c4.update(chunk)
            }
            XCTAssertEqual(c4.finalizeC4(), extras[.c4], "c4 mismatch vs fresh re-read for \(task.relativePath)")
        }

        // `file` rows also carry every algorithm.
        let fileRows = try files(assetId: assetId, in: bundle)
        for file in fileRows {
            let hashRows = try fileHashes(fileId: file.id, in: bundle)
            XCTAssertEqual(Set(hashRows.map(\.algo)), ["xxh64", "md5", "c4"])
        }
    }

    // MARK: 2. Paranoid verify mode

    /// `.paranoid` mode must re-read the SOURCE after every destination has
    /// already verified, and fail the task if a second pass no longer
    /// matches — using `preSourceReReadHook` to simulate the source
    /// changing between the two passes (e.g. bit rot on the card, or the
    /// card being modified concurrently).
    func testParanoidModeCatchesInjectedSourceMutation() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)

        let corruptedRelativePath = "A001/CLIP/clip0.mov"

        final class FireOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            /// Returns `true` the first time it's called, `false` every time after.
            func tryFire() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !fired else { return false }
                fired = true
                return true
            }
        }
        let mutationGuard = FireOnce()
        let hook: @Sendable (URL) -> Void = { url in
            guard url.path.hasSuffix(corruptedRelativePath), mutationGuard.tryFire() else { return }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(Data([0xAB]))
        }

        let bundle = try makeBundle()
        let engine = CopyEngine(
            bundle: bundle,
            config: CopyEngineConfig(maxConcurrentFiles: 1, preSourceReReadHook: hook)
        )

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest],
            label: "paranoid",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload,
            hashAlgos: [.xxh64],
            verifyMode: .paranoid
        )
        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)

        guard let finishedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(finishedJob.state, .failed)
        XCTAssertEqual(finishedJob.verifyMode, .paranoid)

        let allTasks = try tasks(for: jobId, in: bundle)
        guard let corruptedTask = allTasks.first(where: { $0.relativePath == corruptedRelativePath }) else {
            return XCTFail("missing corrupted task")
        }
        XCTAssertEqual(corruptedTask.state, .failed)
        XCTAssertEqual(corruptedTask.errorMessage, "source re-read mismatch (xxh64)")
        XCTAssertTrue(try fileInstances(fileId: corruptedTask.fileId!, in: bundle).isEmpty,
                      "a paranoid mismatch must not create a fileInstance row even though the destination verified")

        let otherTasks = allTasks.filter { $0.id != corruptedTask.id }
        XCTAssertEqual(otherTasks.count, layout.mediaRelativePaths.count - 1)
        XCTAssertTrue(otherTasks.allSatisfy { $0.state == .done })
    }

    /// `.standard` mode must never invoke `preSourceReReadHook` — the source
    /// is only ever read once per task.
    func testStandardModeNeverReReadsSource() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)

        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let counter = CallCounter()

        let bundle = try makeBundle()
        let engine = CopyEngine(
            bundle: bundle,
            config: CopyEngineConfig(preSourceReReadHook: { _ in counter.increment() })
        )

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest],
            label: "standard",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload,
            hashAlgos: [.xxh64],
            verifyMode: .standard
        )
        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)

        guard let finishedJob = try job(jobId, in: bundle) else { return XCTFail("job vanished") }
        XCTAssertEqual(finishedJob.state, .completed)
        XCTAssertEqual(counter.value, 0, "standard mode must never re-read the source")
    }

    // MARK: 3. Verify-only jobs

    /// `createVerifyJob` re-reads existing `fileInstance` copies without
    /// writing anything: a copy corrupted on disk after the original offload
    /// must fail its verify task and flip that instance to `.failed`; every
    /// healthy copy's task must succeed and bump `verifiedAt`.
    func testVerifyOnlyJobDetectsCorruptedInstanceAndBumpsHealthyOnes() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let offloadJobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest],
            label: "initial offload",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )
        try await engine.start(jobId: offloadJobId)
        _ = try await engine.awaitJob(jobId: offloadJobId)

        guard let offloadJob = try job(offloadJobId, in: bundle), let assetId = offloadJob.assetId else {
            return XCTFail("offload job/asset missing")
        }
        XCTAssertEqual(offloadJob.state, .completed)

        let fileRows = try files(assetId: assetId, in: bundle)
        var instanceByFileId: [String: FileInstanceRecord] = [:]
        for file in fileRows {
            guard let instance = try fileInstances(fileId: file.id, in: bundle).first else {
                return XCTFail("missing fileInstance for \(file.relativePath)")
            }
            instanceByFileId[file.id] = instance
        }
        let originalVerifiedAtByFileId = instanceByFileId.mapValues { $0.verifiedAt }

        // Corrupt one destination copy directly on disk, simulating bit rot
        // discovered after the fact.
        let corruptedRelativePath = "A001/CLIP/clip0.mov"
        guard let corruptedFile = fileRows.first(where: { $0.relativePath == corruptedRelativePath }) else {
            return XCTFail("missing fixture file \(corruptedRelativePath)")
        }
        let corruptedInstance = instanceByFileId[corruptedFile.id]!
        do {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: corruptedInstance.absolutePath))
            defer { try? handle.close() }
            try handle.seek(toOffset: 0)
            handle.write(Data([0xFF]))
        }

        // Give the healthy instances' `verifiedAt` a moment to move if the
        // verify job re-stamps `Date()` — avoids a same-millisecond false pass.
        try await Task.sleep(nanoseconds: 5_000_000)

        let verifyJobId = try await engine.createVerifyJob(assetId: assetId, label: "verify copies")
        try await engine.start(jobId: verifyJobId)
        _ = try await engine.awaitJob(jobId: verifyJobId)

        guard let verifyJob = try job(verifyJobId, in: bundle) else { return XCTFail("verify job vanished") }
        XCTAssertEqual(verifyJob.mode, .verify)
        XCTAssertEqual(verifyJob.state, .failed, "one corrupted instance must fail the job")

        let verifyTasks = try tasks(for: verifyJobId, in: bundle)
        XCTAssertEqual(verifyTasks.count, fileRows.count)

        guard let corruptedTask = verifyTasks.first(where: { $0.fileId == corruptedFile.id }) else {
            return XCTFail("missing verify task for corrupted file")
        }
        XCTAssertEqual(corruptedTask.state, .failed)
        XCTAssertEqual(corruptedTask.errorMessage, "verify mismatch (xxh64)")

        let corruptedInstanceAfter = try fileInstances(fileId: corruptedFile.id, in: bundle).first
        XCTAssertEqual(corruptedInstanceAfter?.status, .failed)

        // No writes to media: the verify job has no destinations/copyTaskDestination rows.
        XCTAssertTrue(try engineHasNoDestinations(jobId: verifyJobId, in: bundle))

        for file in fileRows where file.id != corruptedFile.id {
            guard let task = verifyTasks.first(where: { $0.fileId == file.id }) else {
                return XCTFail("missing verify task for \(file.relativePath)")
            }
            XCTAssertEqual(task.state, .done, "healthy file \(file.relativePath) must verify cleanly")

            let instanceAfter = try fileInstances(fileId: file.id, in: bundle).first
            XCTAssertNotNil(instanceAfter?.verifiedAt)
            if let before = originalVerifiedAtByFileId[file.id] ?? nil, let after = instanceAfter?.verifiedAt {
                XCTAssertGreaterThan(after, before, "verifiedAt must be bumped by the verify job")
            }
        }
    }

    private func engineHasNoDestinations(jobId: String, in bundle: LibraryBundle) throws -> Bool {
        try bundle.dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchCount(db) == 0
        }
    }
}
