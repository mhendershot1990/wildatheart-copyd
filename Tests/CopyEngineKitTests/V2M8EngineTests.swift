import XCTest
import GRDB
import LibraryKit
@testable import CopyEngineKit

/// V2-M8: copy pipeline performance — `SyncPolicy` plumbing, parallel
/// per-destination writes/verify and `MultiHasher`'s parallel fan-out.
final class V2M8EngineTests: XCTestCase {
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

    // MARK: 1. SyncPolicy plumbing

    /// Records every `(fd, SyncCall)` issued through `config.syncOperations`,
    /// without actually touching the fd — the point of this test is the
    /// CALL PATTERN each `SyncPolicy` produces, not real flush timing.
    private final class SyncRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var fsyncCount = 0
        private(set) var fullSyncCount = 0

        func record(_ call: SyncCall) {
            lock.lock()
            switch call {
            case .fsync: fsyncCount += 1
            case .fullSync: fullSyncCount += 1
            }
            lock.unlock()
        }
    }

    /// `.perFile`: one `F_FULLFSYNC` per file per destination, and no plain
    /// `fsync` calls at all (no job-end flush either — `.perFile` doesn't
    /// need one, it already flushed everything per-file).
    func testSyncPolicyPerFileIssuesOneFullSyncPerFilePerDestination() async throws {
        let bundle = try makeBundle()
        let recorder = SyncRecorder()
        let config = CopyEngineConfig(
            syncPolicy: .perFile, syncOperations: { _, call in recorder.record(call) }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 2)
        let dest1 = try makeTempDir().appendingPathComponent("d1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("d2", isDirectory: true)

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest1, dest2], label: "sync-perFile",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)

        // 2 files * 2 destinations = 4 per-file full syncs; no plain fsyncs.
        XCTAssertEqual(recorder.fullSyncCount, 4)
        XCTAssertEqual(recorder.fsyncCount, 0)
    }

    /// `.perJob` (the default): one cheap plain `fsync` per file per
    /// destination, PLUS exactly one `F_FULLFSYNC` per destination at job
    /// end.
    func testSyncPolicyPerJobIssuesFsyncPerFileAndOneFullSyncPerDestinationAtJobEnd() async throws {
        let bundle = try makeBundle()
        let recorder = SyncRecorder()
        let config = CopyEngineConfig(
            syncPolicy: .perJob, syncOperations: { _, call in recorder.record(call) }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 2)
        let dest1 = try makeTempDir().appendingPathComponent("d1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("d2", isDirectory: true)

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest1, dest2], label: "sync-perJob",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)

        // 2 files * 2 destinations = 4 per-file plain fsyncs; 2 destinations
        // = 2 job-end full syncs.
        XCTAssertEqual(recorder.fsyncCount, 4)
        XCTAssertEqual(recorder.fullSyncCount, 2)
    }

    /// `.none`: neither call is ever issued.
    func testSyncPolicyNoneIssuesNoFlushAtAll() async throws {
        let bundle = try makeBundle()
        let recorder = SyncRecorder()
        let config = CopyEngineConfig(
            syncPolicy: .none, syncOperations: { _, call in recorder.record(call) }
        )
        let engine = CopyEngine(bundle: bundle, config: config)

        let sourceParent = try makeTempDir()
        let layout = try SmallFixture.make(in: sourceParent, fileCount: 2)
        let dest1 = try makeTempDir().appendingPathComponent("d1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("d2", isDirectory: true)

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest1, dest2], label: "sync-none",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let finalState = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(finalState, .completed)

        XCTAssertEqual(recorder.fsyncCount, 0)
        XCTAssertEqual(recorder.fullSyncCount, 0)
    }

    // MARK: 2. Parallel-write correctness

    /// A 20 MB file with 8 MiB chunks (so it spans multiple chunks, some
    /// full and one partial) fanned out to 3 destinations CONCURRENTLY must
    /// still produce byte-identical, fully-verified copies at every
    /// destination — exercising the new per-chunk `concurrentPerform` write
    /// fan-out end to end via `CopyPipeline` directly.
    func testParallelWriteByteIdenticalAcrossThreeDestinationsMultiChunk() throws {
        let sourceDir = try makeTempDir()
        let sourcePath = sourceDir.appendingPathComponent("bigfile.bin").path

        let sizeBytes = 20 * 1024 * 1024
        var pattern = Data(count: sizeBytes)
        pattern.withUnsafeMutableBytes { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            for i in 0..<bytes.count {
                bytes[i] = UInt8((i * 131 + 7) % 256)
            }
        }
        try pattern.write(to: URL(fileURLWithPath: sourcePath))

        var destRoots: [URL] = []
        var targets: [CopyDestinationTarget] = []
        for i in 0..<3 {
            let root = try makeTempDir().appendingPathComponent("dest\(i)", isDirectory: true)
            destRoots.append(root)
            targets.append(CopyDestinationTarget(destinationId: "d\(i)", rootPath: root.path))
        }

        let config = CopyEngineConfig(chunkSize: 8 * 1024 * 1024)
        let outcome = CopyPipeline.copyAndVerify(
            sourcePath: sourcePath,
            relativePath: "bigfile.bin",
            destinations: targets,
            hashAlgorithms: [.xxh64],
            verifyMode: .standard,
            config: config,
            onProgress: { _ in }
        )

        XCTAssertNil(outcome.writeFailure)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(outcome.destinationResults.count, 3)
        XCTAssertTrue(outcome.destinationResults.allSatisfy { $0.verified })

        for root in destRoots {
            let path = root.appendingPathComponent("bigfile.bin").path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            XCTAssertTrue(
                FileManager.default.contentsEqual(atPath: sourcePath, andPath: path),
                "\(path) must be byte-identical to the 20MB source"
            )
        }
    }

    // MARK: 3. MultiHasher parallel path

    /// A 4 MiB deterministic buffer hashed with all 6 algorithms in ONE
    /// `update` call (>=3 algorithms AND >=1 MiB — takes the parallel
    /// `concurrentPerform` fan-out path) must produce IDENTICAL digests to
    /// the same 6 algorithms fed the same bytes in small (256 KiB, always
    /// under the 1 MiB threshold) sub-chunks — which always takes the serial
    /// path. Forces both code paths and compares.
    func testMultiHasherParallelPathMatchesSerialPathAcrossSixAlgorithms() {
        let sizeBytes = 4 * 1024 * 1024
        var buffer = Data(count: sizeBytes)
        buffer.withUnsafeMutableBytes { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            for i in 0..<bytes.count {
                bytes[i] = UInt8((i * 977 + 13) % 256)
            }
        }

        // Parallel path: one `update` call with the whole 4 MiB buffer.
        let parallel = MultiHasher(HashAlgorithm.allCases)
        parallel.update(buffer)

        // Serial path: every sub-chunk is well under the 1 MiB threshold, so
        // each `update` call individually takes the serial branch regardless
        // of the 6-algorithm count.
        let serial = MultiHasher(HashAlgorithm.allCases)
        let subChunkSize = 256 * 1024
        var offset = 0
        while offset < buffer.count {
            let end = min(offset + subChunkSize, buffer.count)
            serial.update(buffer.subdata(in: offset..<end))
            offset = end
        }

        let parallelDigests = parallel.finalizeHex()
        let serialDigests = serial.finalizeHex()
        XCTAssertEqual(parallelDigests, serialDigests)
        // Sanity: every algorithm actually produced something (a stray
        // fan-out bug that silently dropped an algorithm would show up as a
        // `nil`, which the dictionary equality above wouldn't necessarily
        // catch if it dropped from BOTH sides identically).
        for algo in HashAlgorithm.allCases {
            XCTAssertNotNil(parallelDigests[algo], "missing digest for \(algo)")
        }
    }
}
