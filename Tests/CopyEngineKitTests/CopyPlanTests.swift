import Foundation
import GRDB
import LibraryKit
import XCTest
@testable import CopyEngineKit

/// wah-copyd copy plans: register everything, copy whole clips to their
/// planned folders (card structure kept), skip the rest.
final class CopyPlanTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("plan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private var card: URL { root.appendingPathComponent("card", isDirectory: true) }
    private var dest: URL { root.appendingPathComponent("nas", isDirectory: true) }

    static let redFiles = (1...3).map { "A001_C001_0101XX.RDC/A001_C001_0101XX_00\($0).R3D" }
    static let wavFiles = ["SOUND/a.WAV", "SOUND/b.WAV"]
    static let jpgFiles = ["DCIM/1.JPG", "DCIM/2.JPG"]
    static let rmdFile = "A001_C001_0101XX.RDC/A001_C001_0101XX.RMD"

    static func makeCard(at card: URL) throws {
        for (index, path) in (redFiles + wavFiles + jpgFiles + [rmdFile]).enumerated() {
            let url = card.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index + 1), count: 1_000 + index).write(to: url)
        }
    }

    private var plan: DictionaryPlan {
        var entries: [String: PlanDecision] = [:]
        for path in Self.redFiles {
            entries[path] = PlanDecision(action: .copy, targets: [dest.path: PlanTarget(folder: "Footage/D03/A/A001")])
        }
        for path in Self.wavFiles {
            entries[path] = PlanDecision(action: .copy, targets: [dest.path: PlanTarget(folder: "Audio/Podcast/D03")])
        }
        for path in Self.jpgFiles { entries[path] = PlanDecision(action: .skip) }
        // rmdFile deliberately absent → registered only
        return DictionaryPlan(entries)
    }

    private func makeEngine() throws -> (CopyEngine, LibraryBundle) {
        let bundle = try LibraryBundle.create(at: root.appendingPathComponent("lib.offloadlib"))
        return (CopyEngine(bundle: bundle), bundle)
    }

    func testOffloadCopiesPlannedClipsUnderTheirFoldersAndRegistersEverything() async throws {
        try Self.makeCard(at: card)
        let (engine, bundle) = try makeEngine()
        let jobId = try engine.createJob(
            source: card, destinations: [dest], label: "A001", targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload, plan: plan
        )
        try await engine.start(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(state, .completed)

        let fm = FileManager.default
        for path in Self.redFiles {
            XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent("Footage/D03/A/A001/" + path).path), path)
        }
        for path in Self.wavFiles {
            XCTAssertTrue(fm.fileExists(atPath: dest.appendingPathComponent("Audio/Podcast/D03/" + path).path), path)
        }
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("DCIM").path), "skipped clips are not copied")
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("Footage/D03/A/A001/" + Self.rmdFile).path),
                       "unplanned files are not copied")

        let (job, asset) = try await bundle.dbPool.read { db -> (CopyJobRecord?, AssetRecord?) in
            let job = try CopyJobRecord.fetchOne(db, key: jobId)
            return (job, try job?.assetId.flatMap { try AssetRecord.fetchOne(db, key: $0) })
        }
        XCTAssertEqual(job?.filesTotal, 5, "3 R3D + 2 WAV tasks")
        XCTAssertEqual(asset?.fileCount, 8, "every file on the card is registered")

        // One ASC-MHL history per target folder, paths relative to it.
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("ascmhl").path))
        let footage = try MHLReader.readLatestGeneration(ascmhlFolder: dest.appendingPathComponent("Footage/D03/A/A001/ascmhl"))
        XCTAssertEqual(footage.entries.map(\.relativePath).sorted(), Self.redFiles)
        let audio = try MHLReader.readLatestGeneration(ascmhlFolder: dest.appendingPathComponent("Audio/Podcast/D03/ascmhl"))
        XCTAssertEqual(audio.entries.map(\.relativePath).sorted(), Self.wavFiles)
    }

    func testIndexJobOnlyHashesInPlaceFiles() async throws {
        try Self.makeCard(at: card)
        let (engine, bundle) = try makeEngine()
        var plan = plan
        for path in Self.wavFiles { plan.entries[path] = PlanDecision(action: .inPlace) }
        let jobId = try engine.createJob(
            source: card, destinations: [], label: "A001 in place", targetFolderId: LibraryBundle.rootFolderID,
            mode: .index, plan: plan
        )
        try await engine.start(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(state, .completed)
        let paths = try await bundle.dbPool.read { db in
            try String.fetchAll(db, sql: "SELECT relativePath FROM copyTask WHERE jobId = ? AND state = 'done' ORDER BY relativePath",
                                arguments: [jobId])
        }
        XCTAssertEqual(paths, Self.wavFiles)
    }

    /// Each destination has its own path for a file, or doesn't get it.
    func testEachDestinationHasItsOwnTree() async throws {
        try Self.makeCard(at: card)
        let shuttle = root.appendingPathComponent("shuttle", isDirectory: true)
        let sound = root.appendingPathComponent("sound", isDirectory: true)
        var entries: [String: PlanDecision] = [:]
        for path in Self.redFiles {
            entries[path] = PlanDecision(action: .copy, targets: [
                dest.path: PlanTarget(folder: "Footage/A001"), shuttle.path: PlanTarget(folder: "A001"),
            ])
        }
        for path in Self.wavFiles {
            let name = (path as NSString).lastPathComponent
            entries[path] = PlanDecision(action: .copy, targets: [sound.path: PlanTarget(folder: "Day 3", pathInFolder: name)])
        }
        let (engine, _) = try makeEngine()
        let jobId = try engine.createJob(
            source: card, destinations: [dest, shuttle, sound], label: "A001",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload, plan: DictionaryPlan(entries)
        )
        try await engine.start(jobId: jobId)
        let state = try await engine.awaitJob(jobId: jobId)
        XCTAssertEqual(state, .completed)

        XCTAssertEqual(files(under: dest), Self.redFiles.map { "Footage/A001/" + $0 })
        XCTAssertEqual(files(under: shuttle), Self.redFiles.map { "A001/" + $0 })
        XCTAssertEqual(files(under: sound), ["Day 3/a.WAV", "Day 3/b.WAV"])
        let history = try MHLReader.readLatestGeneration(ascmhlFolder: sound.appendingPathComponent("Day 3/ascmhl"))
        XCTAssertEqual(history.entries.map(\.relativePath), ["a.WAV", "b.WAV"])
    }

    /// A destination root can be a whole share: only the job's own folders are cleaned.
    func testCrashRecoveryLeavesOtherFoldersAlone() async throws {
        try Self.makeCard(at: card)
        let (engine, bundle) = try makeEngine()
        let jobId = try engine.createJob(
            source: card, destinations: [dest], label: "A001", targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload, plan: plan
        )
        try await bundle.dbPool.write { db in
            try db.execute(sql: "UPDATE copyJob SET state = 'running' WHERE id = ?", arguments: [jobId])
        }
        let ours = dest.appendingPathComponent("Audio/Podcast/D03/SOUND/a.WAV.copying")
        let theirs = dest.appendingPathComponent("Other show/b.mov.copying")
        for url in [ours, theirs] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        _ = try await engine.recoverInterruptedJobs()
        XCTAssertFalse(FileManager.default.fileExists(atPath: ours.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: theirs.path))
    }

    /// Every file under `folder`, except ASC-MHL.
    private func files(under folder: URL) -> [String] {
        let found = FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? []
        return found.filter { !$0.contains("ascmhl") && !($0 as NSString).pathExtension.isEmpty && !$0.hasSuffix(".RDC") }.sorted()
    }

    func testTargetValidation() {
        XCTAssertNoThrow(try PlanTarget.validate("Footage/D03/A/A001"))
        for bad in ["/abs", "a/../b", "a//b", "./a", "a/", "a\\b"] {
            XCTAssertThrowsError(try PlanTarget.validate(bad), bad)
        }
    }
}
