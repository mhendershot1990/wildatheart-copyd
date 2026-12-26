import Foundation
import GRDB
import LibraryKit
import XCTest
@testable import CopyEngineKit

/// Files that already exist at a target path: refused by default (untouched),
/// replaced only with `overwrite`, and then never deleted before the new copy
/// verifies — every stop/failure path puts the original back.
final class ExistingTargetTests: XCTestCase {
    private let chunk = 64 * 1024
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("existing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private var card: URL { root.appendingPathComponent("card", isDirectory: true) }
    private var dest: URL { root.appendingPathComponent("dest", isDirectory: true) }
    private let original = Data("the original file that was already there\n".utf8)

    @discardableResult
    private func writeSource(_ name: String = "clip.mov", size: Int) throws -> URL {
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let url = card.appendingPathComponent(name)
        try FixtureCard.deterministicData(seed: 3, count: size).write(to: url)
        return url
    }

    private func writeExisting(_ name: String = "clip.mov", in dir: URL? = nil) throws -> URL {
        let dir = dir ?? dest
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try original.write(to: url)
        return url
    }

    /// Everything left in `dir` besides the final files themselves: backups,
    /// `.copying` partials.
    private func leftovers(in dir: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.contains(ExistingTargets.backupMarker) || $0.hasSuffix(".copying") }.sorted()
    }

    private func copy(
        _ source: URL, overwrite: Bool, config: CopyEngineConfig, verifyMode: VerifyMode = .standard,
        resume: ResumePoint? = nil, onCheckpoint: ((ResumePoint) -> Void)? = nil
    ) -> FileCopyOutcome {
        CopyPipeline.copyAndVerify(
            sourcePath: source.path, relativePath: source.lastPathComponent,
            destinations: [CopyDestinationTarget(destinationId: "d", rootPath: dest.path)],
            hashAlgorithms: [.xxh64], verifyMode: verifyMode, config: config,
            resume: resume, existingTargets: ExistingTargetPolicy(overwrite: overwrite, backupTag: "testtag1"),
            onCheckpoint: onCheckpoint, onProgress: { _ in }
        )
    }

    /// `onChunk` counter that raises the stop flag on chunk `stopAt`.
    private final class StopAt: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var stopped = false
        private let stopAt: Int
        init(_ stopAt: Int) { self.stopAt = stopAt }
        func onChunk() { lock.lock(); count += 1; if count == stopAt { stopped = true }; lock.unlock() }
        func shouldStop() -> Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    private func makeBundle() throws -> LibraryBundle {
        try LibraryBundle.create(at: root.appendingPathComponent("lib.offloadlib"))
    }

    // MARK: - Engine: refuse by default, replace with overwrite

    func testExistingTargetIsRefusedByDefaultAndLeftUntouched() async throws {
        try writeSource("clip.mov", size: 40 * 1024)
        try writeSource("other.mov", size: 20 * 1024)
        let existing = try writeExisting()
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(chunkSize: chunk))
        let jobId = try engine.createJob(
            source: card, destinations: [dest], label: "A001", targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )
        try await engine.start(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)

        XCTAssertEqual(state, .failed)
        XCTAssertEqual(try Data(contentsOf: existing), original, "the existing file must not be touched")
        XCTAssertEqual(leftovers(in: dest), [], "no temp was written for a refused target")
        let tasks = try await bundle.dbPool.read { db in try CopyTaskRecord.fetchAll(db) }
        let refused = try XCTUnwrap(tasks.first { $0.relativePath == "clip.mov" })
        XCTAssertEqual(refused.state, .failed)
        XCTAssertEqual(refused.failureKind, FileFailureKind.targetExists.rawValue)
        XCTAssertTrue(refused.errorMessage?.contains("target exists: \(existing.path)") == true, refused.errorMessage ?? "")
        XCTAssertEqual(tasks.first { $0.relativePath == "other.mov" }?.state, .done, "other files still copy")
    }

    func testOverwriteReplacesAfterVerifyAndLeavesNoBackup() async throws {
        let source = try writeSource(size: 3 * chunk + 123)
        let existing = try writeExisting()
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(chunkSize: chunk))
        let jobId = try engine.createJob(
            source: card, destinations: [dest], label: "A001", targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload, overwrite: true
        )
        try await engine.start(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)

        XCTAssertEqual(state, .completed)
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: source.path, andPath: existing.path))
        XCTAssertEqual(leftovers(in: dest), [])
        let job = try await bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
        XCTAssertEqual(job?.overwrite, true, "the option is persisted for resume")
    }

    /// A retry may replace the copy this task itself verified at one
    /// destination on its first attempt, without `overwrite`.
    func testRetryReplacesItsOwnVerifiedCopyWithoutOverwrite() async throws {
        let source = try writeSource(size: 40 * 1024)
        let dest2 = root.appendingPathComponent("dest2", isDirectory: true)
        let corruptPath = dest2.appendingPathComponent("clip.mov").path
        final class Once: @unchecked Sendable {
            let lock = NSLock()
            var fired = false
            func fire() -> Bool { lock.lock(); defer { lock.unlock() }; if fired { return false }; fired = true; return true }
        }
        let once = Once()
        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(chunkSize: chunk, preVerifyHook: { url in
            guard url.path == corruptPath, once.fire() else { return }
            if let h = try? FileHandle(forWritingTo: url) { h.write(Data([0xFF])); try? h.close() }
        }))
        let jobId = try engine.createJob(
            source: card, destinations: [dest, dest2], label: "A001", targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload, maxRetries: 2
        )
        try await engine.start(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)

        let task = try await bundle.dbPool.read { db in try CopyTaskRecord.fetchOne(db) }
        XCTAssertEqual(state, .completed, task?.errorMessage ?? "")
        XCTAssertEqual(task?.attempt, 1, "one retry ran")
        for d in [dest, dest2] {
            XCTAssertTrue(FileManager.default.contentsEqual(atPath: source.path, andPath: d.appendingPathComponent("clip.mov").path))
            XCTAssertEqual(leftovers(in: d), [])
        }
    }

    // MARK: - Pipeline: the original survives every non-success path

    func testOverwriteStopDuringVerifyKeepsTheOriginal() throws {
        let source = try writeSource(size: 4 * chunk)
        let existing = try writeExisting()
        let stop = StopAt(5)  // 4 copy chunks, then the first verify chunk
        var config = CopyEngineConfig(chunkSize: chunk, onChunk: { stop.onChunk() })
        config.shouldStop = { stop.shouldStop() }

        let outcome = copy(source, overwrite: true, config: config)

        XCTAssertTrue(outcome.stopped)
        XCTAssertFalse(outcome.keptPartial)
        XCTAssertEqual(try Data(contentsOf: existing), original, "the original must be back, with its content")
        XCTAssertEqual(leftovers(in: dest), [])
    }

    /// The checkpoint/keep path: the full new copy goes back to `.copying`,
    /// the original back to its name. Resuming replaces it after verify.
    func testOverwriteStopDuringVerifyWithCheckpointThenResume() throws {
        let source = try writeSource(size: 4 * chunk)
        let existing = try writeExisting()
        let stop = StopAt(5)
        var config = CopyEngineConfig(chunkSize: chunk, onChunk: { stop.onChunk() }, checkpointInterval: Int64(2 * chunk))
        config.shouldStop = { stop.shouldStop() }
        var checkpoint: ResumePoint?

        let outcome = copy(source, overwrite: true, config: config, onCheckpoint: { checkpoint = $0 })

        XCTAssertTrue(outcome.stopped)
        XCTAssertTrue(outcome.keptPartial)
        XCTAssertEqual(checkpoint?.offset, Int64(4 * chunk))
        XCTAssertEqual(try Data(contentsOf: existing), original)
        XCTAssertEqual(leftovers(in: dest), ["clip.mov.copying"], "only our partial, never a backup, between runs")

        let resumed = copy(source, overwrite: true, config: CopyEngineConfig(chunkSize: chunk), resume: checkpoint)
        XCTAssertFalse(resumed.stopped)
        XCTAssertEqual(resumed.resumedFromOffset, Int64(4 * chunk))
        XCTAssertTrue(resumed.destinationResults.allSatisfy(\.verified))
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: source.path, andPath: existing.path))
        XCTAssertEqual(leftovers(in: dest), [])
    }

    func testOverwriteVerifyFailureRestoresTheOriginal() throws {
        let source = try writeSource(size: 2 * chunk)
        let existing = try writeExisting()
        let config = CopyEngineConfig(chunkSize: chunk, preVerifyHook: { url in
            if let h = try? FileHandle(forWritingTo: url) { h.write(Data([0xFF])); try? h.close() }
        })

        let outcome = copy(source, overwrite: true, config: config)

        XCTAssertEqual(outcome.destinationResults.map(\.verified), [false])
        XCTAssertEqual(try Data(contentsOf: existing), original)
        XCTAssertEqual(leftovers(in: dest), [])
    }

    func testOverwriteParanoidMismatchRestoresTheOriginal() throws {
        let source = try writeSource(size: 2 * chunk)
        let existing = try writeExisting()
        let config = CopyEngineConfig(chunkSize: chunk, preSourceReReadHook: { url in
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data([0xAB])); try? h.close() }
        })

        let outcome = copy(source, overwrite: true, config: config, verifyMode: .paranoid)

        XCTAssertNotNil(outcome.paranoidMismatch)
        XCTAssertEqual(outcome.destinationResults.map(\.verified), [false])
        XCTAssertEqual(try Data(contentsOf: existing), original)
        XCTAssertEqual(leftovers(in: dest), [])
    }

    /// `VerifyMode.none`: refused without `overwrite`; with it, the original
    /// only goes once the new copy has the right size.
    func testUnverifiedCopyAndExistingTargets() throws {
        let source = try writeSource(size: 2 * chunk)
        let existing = try writeExisting()
        let config = CopyEngineConfig(chunkSize: chunk)

        let refused = copy(source, overwrite: false, config: config, verifyMode: .none)
        XCTAssertEqual(refused.destinationResults.first?.failureKind, .targetExists)
        XCTAssertEqual(try Data(contentsOf: existing), original)

        let short = CopyEngineConfig(chunkSize: chunk, preVerifyHook: { truncate($0.path, 10) })
        XCTAssertEqual(copy(source, overwrite: true, config: short, verifyMode: .none).destinationResults.map(\.state), [.failed])
        XCTAssertEqual(try Data(contentsOf: existing), original)

        XCTAssertEqual(copy(source, overwrite: true, config: config, verifyMode: .none).destinationResults.map(\.state), [.written])
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: source.path, andPath: existing.path))
        XCTAssertEqual(leftovers(in: dest), [])
    }

    func testVerifyFailureWithoutOverwriteRemovesTheBadCopy() throws {
        let source = try writeSource(size: 2 * chunk)
        let config = CopyEngineConfig(chunkSize: chunk, preVerifyHook: { url in
            if let h = try? FileHandle(forWritingTo: url) { h.write(Data([0xFF])); try? h.close() }
        })

        let outcome = copy(source, overwrite: false, config: config)

        XCTAssertEqual(outcome.destinationResults.map(\.verified), [false])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent(source.lastPathComponent).path))
        XCTAssertEqual(leftovers(in: dest), [])
    }

    /// A file that appears after the early check is still refused at rename
    /// time (`RENAME_EXCL`), and left as it is.
    func testTargetAppearingMidCopyIsRefusedAtRename() throws {
        let source = try writeSource(size: 2 * chunk)
        let finalURL = dest.appendingPathComponent(source.lastPathComponent)
        let data = original
        let config = CopyEngineConfig(chunkSize: chunk, onChunk: {
            if !FileManager.default.fileExists(atPath: finalURL.path) { try? data.write(to: finalURL) }
        })

        let outcome = copy(source, overwrite: false, config: config)

        let result = try XCTUnwrap(outcome.destinationResults.first)
        XCTAssertFalse(result.verified)
        XCTAssertEqual(result.failureKind, .targetExists)
        XCTAssertEqual(result.errorMessage, "target exists: \(finalURL.path)")
        XCTAssertEqual(try Data(contentsOf: finalURL), original)
        XCTAssertEqual(leftovers(in: dest), [])
    }

    func testDirectoryIsNeverReplacedEvenWithOverwrite() throws {
        let source = try writeSource(size: 1024)
        let dir = dest.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try original.write(to: dir.appendingPathComponent("inside"))

        let outcome = copy(source, overwrite: true, config: CopyEngineConfig(chunkSize: chunk))

        XCTAssertEqual(outcome.destinationResults.first?.failureKind, .targetExists)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("inside")), original)
    }

    /// A crash mid-replace leaves the original under its backup name and an
    /// unverified copy at its path; the task's next attempt restores it first.
    func testBackupLeftByACrashIsRestoredByTheNextAttempt() throws {
        let source = try writeSource(size: 1024)
        let finalURL = dest.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try Data("half-verified new copy".utf8).write(to: finalURL)
        try original.write(to: ExistingTargets.backupURL(for: finalURL, tag: "testtag1"))

        let outcome = copy(source, overwrite: false, config: CopyEngineConfig(chunkSize: chunk))

        XCTAssertEqual(outcome.destinationResults.first?.failureKind, .targetExists, "then refused: no overwrite")
        XCTAssertEqual(try Data(contentsOf: finalURL), original)
        XCTAssertEqual(leftovers(in: dest), [])
    }

    func testBackupNamesRoundTrip() {
        let final = URL(fileURLWithPath: "/v/A001/clip.wah-replaced-x.mov")
        let backup = ExistingTargets.backupURL(for: final, tag: "abcd1234")
        XCTAssertEqual(backup.lastPathComponent, ".clip.wah-replaced-x.mov.wah-replaced-abcd1234")
        let parsed = ExistingTargets.parseBackup(backup)
        XCTAssertEqual(parsed?.finalURL.path, final.path)
        XCTAssertEqual(parsed?.tag, "abcd1234")
        XCTAssertNil(ExistingTargets.parseBackup(final))
        XCTAssertEqual(ExistingTargets.tag(for: "3F2A9C1E-0000-4000-8000-000000000000"), "3f2a9c1e")
    }
}
