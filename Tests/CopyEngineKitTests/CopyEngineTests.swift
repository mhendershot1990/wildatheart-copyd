import XCTest
import GRDB
import LibraryKit
@testable import CopyEngineKit

final class CopyEngineTests: XCTestCase {
    // MARK: - Fixtures / helpers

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

    /// Every `.copying` temp file anywhere under `root`, recursively.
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

    private func job(_ jobId: String, in bundle: LibraryBundle) throws -> CopyJobRecord? {
        try bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
    }

    private func destinations(for jobId: String, in bundle: LibraryBundle) throws -> [CopyDestinationRecord] {
        try bundle.dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db)
        }
    }

    private func files(assetId: String, in bundle: LibraryBundle) throws -> [FileRecord] {
        try bundle.dbPool.read { db in
            try FileRecord.filter(Column("assetId") == assetId).fetchAll(db)
        }
    }

    private func fileInstances(fileId: String, in bundle: LibraryBundle) throws -> [FileInstanceRecord] {
        try bundle.dbPool.read { db in
            try FileInstanceRecord.filter(Column("fileId") == fileId).fetchAll(db)
        }
    }

    // MARK: 1. Happy path (also covers zero-byte file, test 3)

    func testHappyPathOffloadTwoDestinations() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)

        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1, dest2],
            label: "Happy path",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )

        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)

        guard let finishedJob = try job(jobId, in: bundle) else {
            return XCTFail("job vanished")
        }
        XCTAssertEqual(finishedJob.state, .completed)
        XCTAssertNil(finishedJob.errorSummary)
        XCTAssertEqual(finishedJob.filesDone, layout.mediaRelativePaths.count)
        XCTAssertEqual(finishedJob.bytesDone, finishedJob.bytesTotal)

        let allTasks = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(allTasks.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(allTasks.allSatisfy { $0.state == .done }, "every task must be done")

        // Byte-identical copies at both destinations, plus verified fileInstance rows.
        for task in allTasks {
            let path1 = dest1.appendingPathComponent(task.relativePath).path
            let path2 = dest2.appendingPathComponent(task.relativePath).path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path1), "missing at dest1: \(task.relativePath)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: path2), "missing at dest2: \(task.relativePath)")
            XCTAssertTrue(
                FileManager.default.contentsEqual(atPath: task.sourcePath, andPath: path1),
                "dest1 copy differs from source for \(task.relativePath)"
            )
            XCTAssertTrue(
                FileManager.default.contentsEqual(atPath: task.sourcePath, andPath: path2),
                "dest2 copy differs from source for \(task.relativePath)"
            )

            let ctds = try taskDestinations(taskId: task.id, in: bundle)
            XCTAssertEqual(ctds.count, 2)
            XCTAssertTrue(ctds.allSatisfy { $0.state == .verified })

            guard let fileId = task.fileId,
                  let file = try await bundle.dbPool.read({ db in try FileRecord.fetchOne(db, key: fileId) }) else {
                return XCTFail("task has no linked file: \(task.relativePath)")
            }
            XCTAssertEqual(file.xxh64, task.sourceXXH64, "file.xxh64 must equal task.sourceXXH64")
            XCTAssertNotNil(file.hashedAt)

            let instances = try fileInstances(fileId: fileId, in: bundle)
            XCTAssertEqual(instances.count, 2, "one fileInstance per destination for \(task.relativePath)")
            XCTAssertTrue(instances.allSatisfy { $0.status == .verified })
            XCTAssertEqual(Set(instances.map(\.rootPath)), Set([dest1.path, dest2.path]))
        }

        // Zero-byte file explicitly: known empty-input XXH64 digest.
        guard let emptyTask = allTasks.first(where: { $0.relativePath.hasSuffix("empty.mov") }) else {
            return XCTFail("fixture must contain empty.mov")
        }
        XCTAssertEqual(emptyTask.sourceXXH64, "ef46db3751d8e999")
        XCTAssertEqual(emptyTask.sizeBytes, 0)

        // No .copying temp files left anywhere.
        XCTAssertTrue(findCopyingFiles(under: dest1).isEmpty)
        XCTAssertTrue(findCopyingFiles(under: dest2).isEmpty)
    }

    // MARK: 2. Corruption at one destination

    func testCorruptionAtOneDestinationFailsThatTaskOnly() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)

        let dest1 = try makeTempDir().appendingPathComponent("dest1", isDirectory: true)
        let dest2 = try makeTempDir().appendingPathComponent("dest2", isDirectory: true)

        let corruptedRelativePath = "A001/CLIP/clip0.mov"
        let corruptedAbsolutePath = dest2.appendingPathComponent(corruptedRelativePath).path

        let bundle = try makeBundle()
        let hook: @Sendable (URL) -> Void = { fileURL in
            guard fileURL.path == corruptedAbsolutePath else { return }
            guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
            defer { try? handle.close() }
            try? handle.seek(toOffset: 0)
            handle.write(Data([0xFF]))
        }
        let engine = CopyEngine(bundle: bundle, config: CopyEngineConfig(preVerifyHook: hook))

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [dest1, dest2],
            label: "Corruption",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .offload
        )

        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)

        guard let finishedJob = try job(jobId, in: bundle) else {
            return XCTFail("job vanished")
        }
        XCTAssertEqual(finishedJob.state, .failed)
        XCTAssertEqual(finishedJob.errorSummary, "1 of \(layout.mediaRelativePaths.count) files failed")

        let allTasks = try tasks(for: jobId, in: bundle)
        guard let corruptedTask = allTasks.first(where: { $0.relativePath == corruptedRelativePath }) else {
            return XCTFail("missing corrupted task")
        }
        XCTAssertEqual(corruptedTask.state, .failed)
        XCTAssertNotNil(corruptedTask.errorMessage)

        let destinationRows = try destinations(for: jobId, in: bundle)
        guard let dest1Row = destinationRows.first(where: { $0.rootPath == dest1.path }),
              let dest2Row = destinationRows.first(where: { $0.rootPath == dest2.path }) else {
            return XCTFail("missing destination rows")
        }
        let ctds = try taskDestinations(taskId: corruptedTask.id, in: bundle)
        let ctdByDest = Dictionary(uniqueKeysWithValues: ctds.map { ($0.destinationId, $0) })
        XCTAssertEqual(ctdByDest[dest1Row.id]?.state, .verified, "uncorrupted destination should still verify")
        XCTAssertEqual(ctdByDest[dest2Row.id]?.state, .failed, "corrupted destination must fail verification")

        // V2-M5 per-destination independence: even though the TASK is `.failed`
        // (unchanged rule — a task is only `.done` once every destination
        // verifies), the destination that DID verify still gets its
        // `fileInstance` row; only the corrupted destination doesn't.
        if let fileId = corruptedTask.fileId {
            let instances = try fileInstances(fileId: fileId, in: bundle)
            XCTAssertEqual(instances.count, 1, "only the surviving destination should have a fileInstance row")
            XCTAssertEqual(instances.first?.rootPath, dest1.path)
            XCTAssertEqual(instances.first?.status, .verified)
        }

        // Every other task must be done and fully verified.
        let otherTasks = allTasks.filter { $0.id != corruptedTask.id }
        XCTAssertEqual(otherTasks.count, layout.mediaRelativePaths.count - 1)
        for task in otherTasks {
            XCTAssertEqual(task.state, .done, "unaffected task \(task.relativePath) must be done")
            let taskCtds = try taskDestinations(taskId: task.id, in: bundle)
            XCTAssertTrue(taskCtds.allSatisfy { $0.state == .verified })
        }
    }

    // MARK: 4. Milestone 8 — thumbState registration by mediaKind

    /// `createJob` must leave video/image rows `pending` (so `ThumbnailService`
    /// will pick them up) and everything else — audio, sidecar, and unrecognized
    /// ("other") extensions — `unsupported` from the start, per
    /// `CopyEngine.initialThumbState`. Uses a small hand-built fixture (rather
    /// than `FixtureCard`, which only has video + sidecar files) to get all five
    /// `MediaKind`s in one job.
    func testCreateJobSetsThumbStateByMediaKind() async throws {
        let sourceParent = try makeTempDir()
        let root = sourceParent.appendingPathComponent("ThumbStateFixture", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([0]).write(to: root.appendingPathComponent("clip.mov"))
        try Data([0]).write(to: root.appendingPathComponent("photo.jpg"))
        try Data([0]).write(to: root.appendingPathComponent("sound.wav"))
        try Data([0]).write(to: root.appendingPathComponent("notes.xml"))
        try Data([0]).write(to: root.appendingPathComponent("misc.xyz123"))

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: root,
            destinations: [],
            label: "thumbstate",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .index
        )

        guard let createdJob = try job(jobId, in: bundle), let assetId = createdJob.assetId else {
            return XCTFail("job/asset missing")
        }
        let fileRows = try files(assetId: assetId, in: bundle)
        let stateByName = Dictionary(uniqueKeysWithValues: fileRows.map { ($0.fileName, $0.thumbState) })

        XCTAssertEqual(stateByName["clip.mov"], .pending, "video files must start pending")
        XCTAssertEqual(stateByName["photo.jpg"], .pending, "image files must start pending")
        XCTAssertEqual(stateByName["sound.wav"], .unsupported, "audio files must start unsupported")
        XCTAssertEqual(stateByName["notes.xml"], .unsupported, "sidecar files must start unsupported")
        XCTAssertEqual(stateByName["misc.xyz123"], .unsupported, "unrecognized ('other') files must start unsupported")
    }

    // MARK: 5. Index mode

    func testIndexModeHashesOnlyNoFilesWritten() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: layout.rootURL,
            destinations: [],
            label: "Index only",
            targetFolderId: LibraryBundle.rootFolderID,
            mode: .index
        )

        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)

        guard let finishedJob = try job(jobId, in: bundle) else {
            return XCTFail("job vanished")
        }
        XCTAssertEqual(finishedJob.state, .completed)
        XCTAssertEqual(try destinations(for: jobId, in: bundle).count, 0)

        let allTasks = try tasks(for: jobId, in: bundle)
        XCTAssertEqual(allTasks.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(allTasks.allSatisfy { $0.state == .done })
        XCTAssertTrue(allTasks.allSatisfy { $0.sourceXXH64 != nil })

        guard let assetId = finishedJob.assetId else { return XCTFail("job has no asset") }
        let fileRows = try files(assetId: assetId, in: bundle)
        XCTAssertEqual(fileRows.count, layout.mediaRelativePaths.count)
        XCTAssertTrue(fileRows.allSatisfy { $0.xxh64 != nil }, "file.xxh64 must be populated in index mode")

        // No fileInstance rows anywhere for this asset — index mode writes nothing.
        for file in fileRows {
            XCTAssertTrue(try fileInstances(fileId: file.id, in: bundle).isEmpty)
        }

        // The source tree itself must be untouched — no stray .copying files.
        XCTAssertTrue(findCopyingFiles(under: layout.rootURL).isEmpty)
    }

    // MARK: 6. V2-M1 — clip detection wired into createJob

    /// `createJob` must, in the same transaction as its `file` rows: write
    /// one `clip` row per `ClipDetector`-detected grouping, set every
    /// member's `file.clipId`, and — for an `.imageSequence` clip only —
    /// leave just the middle frame (index `frameCount / 2`, ascending frame
    /// order) `pending` for thumbnailing while every other member is
    /// `unsupported`. A `.redClip`'s `.R3D` parts are all `pending` like any
    /// other video file (no middle-frame restriction), and a loose file is
    /// unaffected either way.
    func testCreateJobDetectsClipsSetsFileClipIdAndMiddleFrameThumbState() async throws {
        let sourceParent = try makeTempDir()
        let root = sourceParent.appendingPathComponent("ClipFixture", isDirectory: true)
        let fm = FileManager.default

        // A 7-frame ARRIRAW image sequence (7-digit frame numbers, ARRI style).
        let seqName = "C001C003_250110_R25P"
        let seqDir = root.appendingPathComponent(seqName, isDirectory: true)
        try fm.createDirectory(at: seqDir, withIntermediateDirectories: true)
        let frameNumbers = Array(885_528...885_534) // 7 frames
        var seqRelativePaths: [String] = []
        for frame in frameNumbers {
            let name = "\(seqName).\(String(format: "%07d", frame)).arx"
            try Data([0]).write(to: seqDir.appendingPathComponent(name))
            seqRelativePaths.append("\(seqName)/\(name)")
        }

        // A RED `.RDC` folder with 3 `.R3D` parts.
        let rdcDir = root.appendingPathComponent("B001_C001.RDC", isDirectory: true)
        try fm.createDirectory(at: rdcDir, withIntermediateDirectories: true)
        for i in 1...3 {
            try Data([0]).write(to: rdcDir.appendingPathComponent("B001_C001_\(String(format: "%03d", i)).R3D"))
        }

        // A loose (non-clip) video file.
        try Data([0]).write(to: root.appendingPathComponent("loose.mov"))

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: root, destinations: [], label: "clips", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )

        guard let createdJob = try job(jobId, in: bundle), let assetId = createdJob.assetId else {
            return XCTFail("job/asset missing")
        }

        let clips = try await bundle.dbPool.read { db in
            try ClipRecord.filter(Column("assetId") == assetId).fetchAll(db)
        }
        XCTAssertEqual(clips.count, 2, "one imageSequence clip + one redClip")

        guard let seqClip = clips.first(where: { $0.clipType == .imageSequence }) else {
            return XCTFail("missing imageSequence clip")
        }
        XCTAssertEqual(seqClip.name, seqName)
        XCTAssertEqual(seqClip.frameCount, 7)
        XCTAssertEqual(seqClip.firstFrame, 885_528)
        XCTAssertEqual(seqClip.lastFrame, 885_534)

        guard let redClip = clips.first(where: { $0.clipType == .redClip }) else {
            return XCTFail("missing redClip")
        }
        XCTAssertEqual(redClip.name, "B001_C001")
        XCTAssertEqual(redClip.frameCount, 3)

        let fileRows = try files(assetId: assetId, in: bundle)
        let fileByRelativePath = Dictionary(uniqueKeysWithValues: fileRows.map { ($0.relativePath, $0) })

        // Every sequence frame's file.clipId points at the sequence clip.
        for relativePath in seqRelativePaths {
            guard let file = fileByRelativePath[relativePath] else {
                return XCTFail("missing file row for \(relativePath)")
            }
            XCTAssertEqual(file.clipId, seqClip.id)
        }

        // Exactly one sequence member is `pending` — the middle frame, index
        // frameCount/2 = 3 (0-based) in ascending-frame order, i.e. the 4th
        // of 7 frames: 885531. Every other member is `unsupported`.
        let seqFiles = seqRelativePaths.compactMap { fileByRelativePath[$0] }
        let pendingSeqFiles = seqFiles.filter { $0.thumbState == .pending }
        XCTAssertEqual(pendingSeqFiles.count, 1, "exactly one middle frame must be pending")
        XCTAssertEqual(pendingSeqFiles.first?.fileName, "\(seqName).0885531.arx")
        XCTAssertEqual(seqFiles.filter { $0.thumbState == .unsupported }.count, 6)

        // Every RED part's file.clipId points at the redClip, and is
        // `pending` like any other video file — no middle-frame restriction.
        let redRelativePaths = (1...3).map { "B001_C001.RDC/B001_C001_\(String(format: "%03d", $0)).R3D" }
        let redFiles = redRelativePaths.compactMap { fileByRelativePath[$0] }
        XCTAssertEqual(redFiles.count, 3)
        XCTAssertTrue(redFiles.allSatisfy { $0.clipId == redClip.id })
        XCTAssertTrue(redFiles.allSatisfy { $0.thumbState == .pending })

        // The loose file is unaffected: no clip, normal per-mediaKind thumbState.
        guard let looseFile = fileByRelativePath["loose.mov"] else { return XCTFail("missing loose.mov") }
        XCTAssertNil(looseFile.clipId)
        XCTAssertEqual(looseFile.thumbState, .pending)
    }

    // MARK: 7. V2-M2 — CardDetector wired into createJob

    private func asset(_ assetId: String, in bundle: LibraryBundle) throws -> AssetRecord? {
        try bundle.dbPool.read { db in try AssetRecord.fetchOne(db, key: assetId) }
    }

    /// A recognized ARRI card layout must make `createJob` register the
    /// asset as `.cameraCard` with `cameraVendor`/`reelName` populated from
    /// `CardDetector`, rather than v1's unconditional `.folder`.
    func testCreateJobDetectsArriCardAndSetsVendorReel() async throws {
        let sourceParent = try makeTempDir()
        let root = sourceParent.appendingPathComponent("ArriCardFixture", isDirectory: true)
        let clipDir = root
            .appendingPathComponent("ocn", isDirectory: true)
            .appendingPathComponent("C001R25P", isDirectory: true)
            .appendingPathComponent("C001R25P", isDirectory: true)
            .appendingPathComponent("C001C003_250110_R25P", isDirectory: true)
        try FileManager.default.createDirectory(at: clipDir, withIntermediateDirectories: true)
        for frame in 0..<5 {
            let name = "C001C003_250110_R25P.\(String(format: "%07d", frame)).arx"
            try Data([0]).write(to: clipDir.appendingPathComponent(name))
        }

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: root, destinations: [], label: "arri card", targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )

        guard let createdJob = try job(jobId, in: bundle), let assetId = createdJob.assetId else {
            return XCTFail("job/asset missing")
        }
        guard let registeredAsset = try asset(assetId, in: bundle) else { return XCTFail("asset missing") }
        XCTAssertEqual(registeredAsset.kind, .cameraCard)
        XCTAssertEqual(registeredAsset.cameraVendor, .arri)
        XCTAssertEqual(registeredAsset.reelName, "C001R25P")
    }

    /// v1 behavior preserved: a plain folder with no camera-card markers
    /// stays `.folder` with `cameraVendor`/`reelName` both `nil`.
    func testCreateJobPlainFolderStaysFolderKindWithNilVendor() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [], label: "plain folder",
            targetFolderId: LibraryBundle.rootFolderID, mode: .index
        )

        guard let createdJob = try job(jobId, in: bundle), let assetId = createdJob.assetId else {
            return XCTFail("job/asset missing")
        }
        guard let registeredAsset = try asset(assetId, in: bundle) else { return XCTFail("asset missing") }
        XCTAssertEqual(registeredAsset.kind, .folder, "unrecognized layout must stay .folder, matching v1")
        XCTAssertNil(registeredAsset.cameraVendor)
        XCTAssertNil(registeredAsset.reelName)
    }

    /// Volume-identity columns (`asset.originVolumeUUID`/`originVolumeName`,
    /// `copyJob.sourceVolumeUUID`, `copyDestination.volumeUUID`) must never
    /// crash `createJob` on a plain temp-dir source/destination, and must be
    /// written whenever `URLResourceValues` actually resolves one — which it
    /// does for any real, existing local path (the boot volume's own UUID,
    /// absent a distinct card/external volume in this test environment).
    func testCreateJobPopulatesVolumeIdentityWithoutCrashing() async throws {
        let sourceParent = try makeTempDir()
        let layout = try FixtureCard.make(in: sourceParent)
        let dest = try makeTempDir().appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let bundle = try makeBundle()
        let engine = CopyEngine(bundle: bundle)

        let jobId = try await engine.createJob(
            source: layout.rootURL, destinations: [dest], label: "volume identity",
            targetFolderId: LibraryBundle.rootFolderID, mode: .offload
        )

        guard let createdJob = try job(jobId, in: bundle), let assetId = createdJob.assetId else {
            return XCTFail("job/asset missing")
        }
        guard let registeredAsset = try asset(assetId, in: bundle) else { return XCTFail("asset missing") }

        if let expectedSourceUUID = try? layout.rootURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString {
            XCTAssertEqual(createdJob.sourceVolumeUUID, expectedSourceUUID)
            XCTAssertEqual(registeredAsset.originVolumeUUID, expectedSourceUUID)
        }

        let destinationRows = try destinations(for: jobId, in: bundle)
        guard let destRow = destinationRows.first else { return XCTFail("missing destination row") }
        if let expectedDestUUID = try? dest.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString {
            XCTAssertEqual(destRow.volumeUUID, expectedDestUUID)
        }
    }
}
