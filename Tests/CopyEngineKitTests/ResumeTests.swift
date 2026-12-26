import Foundation
import GRDB
import LibraryKit
import XCTest
@testable import CopyEngineKit

/// wah-copyd M3: byte-level resume and source verification.
///
/// One 1 MiB file, 64 KiB chunks, a 128 KiB checkpoint interval: a pause
/// landed after the 7th chunk leaves a checkpoint at 6 chunks (384 KiB), so a
/// resume must continue from there instead of byte 0.
final class ResumeTests: XCTestCase {
    private let chunk = 64 * 1024
    private let fileSize = 1024 * 1024
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("m3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private var card: URL { root.appendingPathComponent("card", isDirectory: true) }
    private var destA: URL { root.appendingPathComponent("destA", isDirectory: true) }
    private var destB: URL { root.appendingPathComponent("destB", isDirectory: true) }

    @discardableResult
    private func writeFile(_ name: String, size: Int, seed: UInt8 = 7) throws -> URL {
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: size)
        var x = UInt32(seed) &* 2_654_435_761
        for i in 0..<size {
            x = x &* 1_664_525 &+ 1_013_904_223
            bytes[i] = UInt8(truncatingIfNeeded: x >> 24)
        }
        let url = card.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func makeEngine(
        bundle: LibraryBundle? = nil, onChunk: (@Sendable () -> Void)? = nil, events: EventLog = EventLog()
    ) throws -> (CopyEngine, LibraryBundle) {
        let bundle = try bundle ?? LibraryBundle.create(at: root.appendingPathComponent("lib.offloadlib"))
        var config = CopyEngineConfig(
            chunkSize: chunk, maxConcurrentFiles: 1, onChunk: onChunk,
            eventSink: { events.record($0) }, checkpointInterval: Int64(2 * chunk)
        )
        config.bufferPool = BufferPool(budgetBytes: 64 * chunk, watchMemoryPressure: false)
        return (CopyEngine(bundle: bundle, config: config), bundle)
    }

    private func createJob(_ engine: CopyEngine, maxRetries: Int = 1, hashAlgos: [HashAlgorithm] = [.xxh64],
                           verifyMode: VerifyMode = .standard) throws -> String {
        try engine.createJob(
            source: card, destinations: [destA, destB], label: "A001",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload, hashAlgos: hashAlgos, verifyMode: verifyMode,
            maxRetries: maxRetries
        )
    }

    private func partialSize(_ dest: URL, _ name: String) -> Int64? {
        let url = dest.appendingPathComponent(name + ".copying")
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private func checkpoints(_ bundle: LibraryBundle) throws -> [CopyTaskCheckpointRecord] {
        try bundle.dbPool.read { db in try CopyTaskCheckpointRecord.fetchAll(db) }
    }

    /// Starts the job, waits for the gate (chunk N), pauses, then releases the gate.
    private func pauseMidFile(_ engine: CopyEngine, jobId: String, gate: Gate) async throws {
        try await engine.start(jobId: jobId)
        await gate.reached.waitAsync()
        let pause = Task { await engine.pause(jobId: jobId) }
        try await Task.sleep(nanoseconds: 50_000_000)
        gate.release.signal()
        await pause.value
    }

    // MARK: - Resume

    func testPauseKeepsCheckpointedPartialsAndResumeContinuesFromThem() async throws {
        let source = try writeFile("BIG.MOV", size: fileSize)
        let gate = Gate(triggerAt: 7)
        let events = EventLog()
        let (engine, bundle) = try makeEngine(onChunk: { gate.onChunk() }, events: events)
        let jobId = try createJob(engine)

        try await pauseMidFile(engine, jobId: jobId, gate: gate)

        let saved = try XCTUnwrap(try checkpoints(bundle).first)
        XCTAssertEqual(saved.offset, Int64(6 * chunk))
        XCTAssertGreaterThanOrEqual(partialSize(destA, "BIG.MOV") ?? 0, saved.offset, "partial kept at destination A")
        XCTAssertGreaterThanOrEqual(partialSize(destB, "BIG.MOV") ?? 0, saved.offset, "partial kept at destination B")

        try await engine.resume(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(state, .completed)

        let finished = try XCTUnwrap(events.files.last)
        XCTAssertTrue(finished.success)
        XCTAssertEqual(finished.resumedFromOffset, Int64(6 * chunk), "resumed, not restarted")
        for dest in [destA, destB] {
            XCTAssertTrue(FileManager.default.contentsEqual(atPath: source.path, andPath: dest.appendingPathComponent("BIG.MOV").path))
            XCTAssertNil(partialSize(dest, "BIG.MOV"))
        }
        XCTAssertTrue(try checkpoints(bundle).isEmpty, "checkpoint removed once the file is done")
    }

    /// Without verification: a pause mid-file leaves that file unfinished, and
    /// the resume finishes it without copying the finished one again.
    func testUnverifiedJobResumesOnlyTheUnfinishedFile() async throws {
        try writeFile("1.MOV", size: fileSize)
        try writeFile("2.MOV", size: fileSize)
        let gate = Gate(triggerAt: 16 + 7)  // nothing is read back, so this is mid second file
        let events = EventLog()
        let (engine, bundle) = try makeEngine(onChunk: { gate.onChunk() }, events: events)
        let jobId = try createJob(engine, verifyMode: .none)
        try await pauseMidFile(engine, jobId: jobId, gate: gate)

        let done = try XCTUnwrap(events.files.first)
        XCTAssertEqual(events.files.count, 1)
        let unfinished = done.relativePath == "1.MOV" ? "2.MOV" : "1.MOV"
        XCTAssertFalse(FileManager.default.fileExists(atPath: destA.appendingPathComponent(unfinished).path))

        try await engine.resume(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(state, .completed)
        XCTAssertEqual(events.files.map(\.relativePath), [done.relativePath, unfinished])
        XCTAssertEqual(events.files.last?.resumedFromOffset, Int64(6 * chunk))
        for name in ["1.MOV", "2.MOV"] {
            XCTAssertTrue(FileManager.default.contentsEqual(
                atPath: card.appendingPathComponent(name).path, andPath: destB.appendingPathComponent(name).path))
        }
        let states = try await bundle.dbPool.read { db in try CopyTaskDestinationRecord.fetchAll(db).map(\.state) }
        XCTAssertEqual(states, [.written, .written, .written, .written])
    }

    func testCorruptedPartialIsDetectedAndTheFileRestarts() async throws {
        let source = try writeFile("BIG.MOV", size: fileSize)
        let gate = Gate(triggerAt: 7)
        let events = EventLog()
        let (engine, _) = try makeEngine(onChunk: { gate.onChunk() }, events: events)
        let jobId = try createJob(engine)
        try await pauseMidFile(engine, jobId: jobId, gate: gate)

        // Flip one byte inside the checkpointed prefix of destination B.
        let partial = destB.appendingPathComponent("BIG.MOV.copying")
        let handle = try FileHandle(forUpdating: partial)
        try handle.seek(toOffset: 1000)
        let original = try XCTUnwrap(try handle.read(upToCount: 1)).first!
        try handle.seek(toOffset: 1000)
        try handle.write(contentsOf: Data([original ^ 0xFF]))
        try handle.close()

        try await engine.resume(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(state, .completed)
        let finished = try XCTUnwrap(events.files.last)
        XCTAssertEqual(finished.resumedFromOffset, 0, "a bad prefix must restart from byte 0")
        XCTAssertTrue(finished.notes.contains { $0.contains("rejected") })
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: source.path, andPath: destB.appendingPathComponent("BIG.MOV").path))
    }

    func testCrashRecoveryKeepsCheckpointedPartialsOnly() async throws {
        try writeFile("BIG.MOV", size: fileSize)
        let gate = Gate(triggerAt: 7)
        let (engine, bundle) = try makeEngine(onChunk: { gate.onChunk() })
        let jobId = try createJob(engine)
        try await pauseMidFile(engine, jobId: jobId, gate: gate)

        // Simulate a crash mid-run: job `.running`, task `.copying`, plus a
        // stray fragment with no checkpoint.
        try await bundle.dbPool.write { db in
            try db.execute(sql: "UPDATE copyJob SET state = 'running' WHERE id = ?", arguments: [jobId])
            try db.execute(sql: "UPDATE copyTask SET state = 'copying' WHERE jobId = ?", arguments: [jobId])
        }
        let stray = destA.appendingPathComponent("other.mov.copying")
        try Data("fragment".utf8).write(to: stray)

        let events = EventLog()
        let (restarted, _) = try makeEngine(bundle: bundle, events: events)
        let awaited1 = try await restarted.recoverInterruptedJobs()
        XCTAssertEqual(awaited1, [jobId])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path), "unchecked fragment deleted")
        XCTAssertNotNil(partialSize(destA, "BIG.MOV"), "checkpointed partial kept")

        try await restarted.resume(jobId: jobId)
        let awaited2 = try await restarted.awaitJob(jobId: jobId)
        XCTAssertEqual(awaited2, .completed)
        XCTAssertEqual(events.files.last?.resumedFromOffset, Int64(6 * chunk))
    }

    func testCancellingAPausedJobDiscardsPartialsAndCheckpoints() async throws {
        try writeFile("BIG.MOV", size: fileSize)
        let gate = Gate(triggerAt: 7)
        let (engine, bundle) = try makeEngine(onChunk: { gate.onChunk() })
        let jobId = try createJob(engine)
        try await pauseMidFile(engine, jobId: jobId, gate: gate)
        XCTAssertFalse(try checkpoints(bundle).isEmpty)

        await engine.cancel(jobId: jobId)
        let job = try await bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
        XCTAssertEqual(job?.state, .cancelled)
        XCTAssertTrue(try checkpoints(bundle).isEmpty)
        XCTAssertNil(partialSize(destA, "BIG.MOV"))
        XCTAssertNil(partialSize(destB, "BIG.MOV"))
    }

    func testSmallFilesStillDiscardPartialsOnPause() async throws {
        try writeFile("SMALL.MOV", size: chunk + 10)  // below the checkpoint interval
        try writeFile("SMALL2.MOV", size: chunk + 10, seed: 3)
        let gate = Gate(triggerAt: 1)
        let (engine, bundle) = try makeEngine(onChunk: { gate.onChunk() })
        let jobId = try createJob(engine)
        try await pauseMidFile(engine, jobId: jobId, gate: gate)
        XCTAssertTrue(try checkpoints(bundle).isEmpty)
        XCTAssertNil(partialSize(destA, "SMALL.MOV"))
        XCTAssertNil(partialSize(destA, "SMALL2.MOV"))
    }

    // MARK: - Source verification

    func testSourceModifiedAfterScanFailsAsSourceChanged() async throws {
        let source = try writeFile("A.MOV", size: 10_000)
        let events = EventLog()
        let (engine, _) = try makeEngine(events: events)
        let jobId = try createJob(engine)
        let handle = try FileHandle(forWritingTo: source)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("appended".utf8))
        try handle.close()

        try await engine.start(jobId: jobId)
        let awaited3 = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(awaited3, .failed)
        XCTAssertEqual(events.files.last?.failureKind, FileFailureKind.sourceChanged.rawValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destA.appendingPathComponent("A.MOV").path))
    }

    func testSourceGrowingDuringCopyFailsAsSourceChanged() async throws {
        let source = try writeFile("A.MOV", size: 4 * chunk)
        let appended = Once()
        let events = EventLog()
        let (engine, _) = try makeEngine(onChunk: {
            appended.run {
                let handle = try? FileHandle(forWritingTo: source)
                _ = try? handle?.seekToEnd()
                try? handle?.write(contentsOf: Data(repeating: 1, count: 100))
                try? handle?.close()
            }
        }, events: events)
        let jobId = try createJob(engine)
        try await engine.start(jobId: jobId)
        let awaited4 = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(awaited4, .failed)
        XCTAssertEqual(events.files.last?.failureKind, FileFailureKind.sourceChanged.rawValue)
        XCTAssertNil(partialSize(destA, "A.MOV"), "no partial left behind")
    }

    func testSourceIsCheckedAgainstTheCardsOwnASCMHL() async throws {
        let good = try writeFile("GOOD.MOV", size: 5_000, seed: 1)
        try writeFile("BAD.MOV", size: 5_000, seed: 2)
        let goodHashes = try hashes(of: good, [.xxh64, .md5])
        _ = try MHLWriter.writeGeneration(
            destinationRoot: card,
            entries: [
                MHLEntry(relativePath: "GOOD.MOV", sizeBytes: 5_000, hashes: goodHashes, hashDate: Date()),
                MHLEntry(relativePath: "BAD.MOV", sizeBytes: 5_000, hashes: [.xxh64: "0123456789abcdef"], hashDate: Date()),
            ],
            creatorInfo: MHLCreatorInfo(toolName: "camera", toolVersion: "1", hostname: "cam", creationDate: Date())
        )

        let events = EventLog()
        let (engine, bundle) = try makeEngine(events: events)
        let jobId = try createJob(engine, hashAlgos: [.xxh64])  // md5 not requested
        try await engine.start(jobId: jobId)
        let awaited5 = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(awaited5, .failed)

        let byPath = Dictionary(uniqueKeysWithValues: events.files.map { ($0.relativePath, $0) })
        XCTAssertEqual(byPath["GOOD.MOV"]?.success, true)
        XCTAssertEqual(byPath["GOOD.MOV"]?.sourceHashes["md5"], goodHashes[.md5], "card manifest's md5 computed too")
        XCTAssertEqual(byPath["BAD.MOV"]?.success, false)
        XCTAssertEqual(byPath["BAD.MOV"]?.failureKind, FileFailureKind.sourceManifestMismatch.rawValue)
        let badTask = try await bundle.dbPool.read { db in
            try CopyTaskRecord.filter(Column("relativePath") == "BAD.MOV").fetchOne(db)
        }
        XCTAssertEqual(badTask?.failureKind, "source_manifest_mismatch")
    }

    func testUnreadableSourceReportsOffset() {
        let buffer = ChunkBuffer(capacity: 1024)
        XCTAssertThrowsError(try PosixIO.fill(buffer, from: -1, at: 4096)) { error in
            let readError = error as? SourceReadError
            XCTAssertEqual(readError?.offset, 4096)
            XCTAssertEqual(readError?.code, EBADF)
        }
    }

    private func hashes(of url: URL, _ algos: [HashAlgorithm]) throws -> [HashAlgorithm: String] {
        let hasher = MultiHasher(algos)
        hasher.update(try Data(contentsOf: url))
        return hasher.finalizeHex()
    }
}

// MARK: - Test doubles

/// Blocks the `triggerAt`-th `onChunk` call until released (fires once).
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let triggerAt: Int
    let reached = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    init(triggerAt: Int) {
        self.triggerAt = triggerAt
    }

    func onChunk() {
        lock.lock()
        count += 1
        let fire = count == triggerAt
        lock.unlock()
        if fire {
            reached.signal()
            release.wait()
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [FileFinishedEvent] = []

    func record(_ event: EngineEvent) {
        guard case let .fileFinished(file) = event else { return }
        lock.lock()
        storage.append(file)
        lock.unlock()
    }

    var files: [FileFinishedEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
