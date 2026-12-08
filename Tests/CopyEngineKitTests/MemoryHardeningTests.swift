import Foundation
import GRDB
import LibraryKit
import XCTest
@testable import CopyEngineKit

/// wah-copyd M2: bounded buffers, staged job creation, streamed MHL.
final class MemoryHardeningTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("m2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeCard(files: Int, size: Int) throws -> URL {
        let card = root.appendingPathComponent("card", isDirectory: true)
        for index in 0..<files {
            let dir = card.appendingPathComponent(String(format: "D%02d", index % 7), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: UInt8(index % 251), count: size + index)
                .write(to: dir.appendingPathComponent(String(format: "F%04d.MOV", index)))
        }
        return card
    }

    // MARK: - BufferPool

    func testPoolNeverExceedsBudgetUnderConcurrency() {
        let chunk = 64 * 1024
        let pool = BufferPool(budgetBytes: 4 * chunk, watchMemoryPressure: false)
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            let buffers = pool.acquire(count: 2, size: chunk)
            usleep(200)
            pool.release(buffers)
        }
        XCTAssertLessThanOrEqual(pool.peakInUseBytes, 4 * chunk)
        XCTAssertEqual(pool.peakInUseBytes % (2 * chunk), 0)
    }

    func testOversizedRequestStillRunsWhenIdle() {
        let pool = BufferPool(budgetBytes: 1024, watchMemoryPressure: false)
        let buffers = pool.acquire(count: 2, size: 4096)  // larger than the whole budget
        XCTAssertEqual(buffers.count, 2)
        pool.release(buffers)
    }

    func testCriticalPressureSerializesAndNotifies() {
        let chunk = 4096
        let pool = BufferPool(budgetBytes: 100 * chunk, watchMemoryPressure: false)
        let seen = LockedLevels()
        pool.addPressureObserver { seen.append($0) }
        pool.setPressure(.critical)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let buffers = pool.acquire(count: 2, size: chunk)
            usleep(100)
            pool.release(buffers)
        }
        XCTAssertEqual(pool.peakInUseBytes, 2 * chunk, "critical pressure admits one file at a time")
        pool.setPressure(.normal)
        XCTAssertEqual(seen.values, [.critical, .normal])
    }

    // MARK: - Engine with a small pool

    func testOffloadWithTinyBudgetCompletesAndStaysWithinIt() async throws {
        let card = try makeCard(files: 40, size: 100_000)
        let chunk = 16 * 1024
        let pool = BufferPool(budgetBytes: 6 * chunk, watchMemoryPressure: false)
        let bundle = try LibraryBundle.create(at: root.appendingPathComponent("lib.offloadlib"))
        let engine = CopyEngine(
            bundle: bundle,
            config: CopyEngineConfig(chunkSize: chunk, maxConcurrentFiles: 8, bufferPool: pool)
        )
        let jobId = try engine.createJob(
            source: card,
            destinations: [root.appendingPathComponent("a"), root.appendingPathComponent("b")],
            label: "A001", targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(state, .completed)
        XCTAssertLessThanOrEqual(pool.peakInUseBytes, 6 * chunk)

        let job = try await bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
        XCTAssertEqual(job?.filesTotal, 40)
        XCTAssertEqual(job?.filesDone, 40)
        XCTAssertEqual(job?.isStaging, false)
    }

    // MARK: - Staged creation

    func testBatchedCreationMatchesFullScanAndClearsStaging() throws {
        let count = CopyEngine.insertBatchSize + 150  // forces more than one batch
        let card = try makeCard(files: count, size: 10)
        let bundle = try LibraryBundle.create(at: root.appendingPathComponent("lib.offloadlib"))
        let engine = CopyEngine(bundle: bundle)
        let jobId = try engine.createJob(
            source: card, destinations: [root.appendingPathComponent("a")],
            label: "A001", targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        let scanned = try FileScanner.scan(root: card)
        try bundle.dbPool.read { db in
            let job = try XCTUnwrap(try CopyJobRecord.fetchOne(db, key: jobId))
            XCTAssertFalse(job.isStaging)
            XCTAssertEqual(job.filesTotal, scanned.count)
            XCTAssertEqual(job.bytesTotal, scanned.reduce(0) { $0 + $1.sizeBytes })
            let paths = try String.fetchAll(db, sql: "SELECT relativePath FROM copyTask WHERE jobId = ? ORDER BY relativePath", arguments: [jobId])
            XCTAssertEqual(paths, scanned.map(\.relativePath))
            XCTAssertEqual(try CopyTaskDestinationRecord.fetchCount(db), scanned.count)
        }
    }

    func testCrashDuringCreationLeavesStagingJobThatIsPurged() async throws {
        let card = try makeCard(files: 5, size: 10)
        let bundle = try LibraryBundle.create(at: root.appendingPathComponent("lib.offloadlib"))
        let engine = CopyEngine(bundle: bundle)
        let jobId = try engine.createJob(
            source: card, destinations: [root.appendingPathComponent("a")],
            label: "A001", targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        // Simulate a crash before the final commit: flip it back to staging.
        try await bundle.dbPool.write { db in
            try db.execute(sql: "UPDATE copyJob SET isStaging = 1 WHERE id = ?", arguments: [jobId])
        }
        let requeued = try await engine.requeueScheduledJobs()
        XCTAssertEqual(requeued, [], "staging jobs must never be queued")

        let purged = try await engine.purgeStagingJobs()
        XCTAssertEqual(purged, [jobId])
        try await bundle.dbPool.read { db in
            XCTAssertEqual(try CopyJobRecord.fetchCount(db), 0)
            XCTAssertEqual(try CopyTaskRecord.fetchCount(db), 0)
            XCTAssertEqual(try FileRecord.fetchCount(db), 0)
            XCTAssertEqual(try AssetRecord.fetchCount(db), 0)
        }
    }

    // MARK: - Streamed MHL

    func testStreamedGenerationParsesAndEscapes() throws {
        let destination = root.appendingPathComponent("dest", isDirectory: true)
        let info = MHLCreatorInfo(toolName: "wah", toolVersion: "1", hostname: "h&<host>", creationDate: Date(), operatorName: "O'Brien")
        let entries = [
            MHLEntry(relativePath: "b/clip & \"take\" <2>.mov", sizeBytes: 5, hashes: [.xxh64: "aa", .md5: "bb"], hashDate: Date()),
            MHLEntry(relativePath: "a.mov", sizeBytes: 3, xxh64: "cc", hashDate: Date()),
        ]
        let first = try MHLWriter.writeGeneration(destinationRoot: destination, entries: entries, creatorInfo: info)
        let manifest = try MHLReader.read(fileAt: first)
        XCTAssertEqual(manifest.entries.map(\.relativePath), ["a.mov", "b/clip & \"take\" <2>.mov"])
        XCTAssertEqual(manifest.entries.last?.hashes[.md5], "bb")

        let document = try XMLDocument(contentsOf: first)
        XCTAssertEqual(try document.nodes(forXPath: "//hostname").first?.stringValue, "h&<host>")
        XCTAssertEqual(try document.nodes(forXPath: "//hash/xxh64/@action").first?.stringValue, "original")

        // Second generation: same paths are now "verified".
        let second = try MHLWriter.writeGeneration(destinationRoot: destination, entries: entries, creatorInfo: info)
        let again = try XMLDocument(contentsOf: second)
        let actions = try again.nodes(forXPath: "//hash/xxh64/@action").compactMap(\.stringValue)
        XCTAssertEqual(Set(actions), ["verified"])
    }
}

private final class LockedLevels: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [BufferPool.Pressure] = []

    func append(_ level: BufferPool.Pressure) {
        lock.lock()
        storage.append(level)
        lock.unlock()
    }

    var values: [BufferPool.Pressure] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
