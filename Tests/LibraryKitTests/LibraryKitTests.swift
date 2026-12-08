import XCTest
import GRDB
@testable import LibraryKit

final class LibraryKitTests: XCTestCase {
    // MARK: - Fixtures

    /// A fresh `.offloadlib` URL in the system temp directory. Not created on disk.
    private func makeBundleURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("offloadlib")
    }

    /// Creates a bundle at a fresh temp URL and schedules its cleanup at test teardown.
    private func makeBundle() throws -> LibraryBundle {
        let url = makeBundleURL()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return try LibraryBundle.create(at: url)
    }

    private func insert<T: PersistableRecord>(_ record: T, in pool: DatabasePool) throws {
        try pool.write { db in try record.insert(db) }
    }

    private func makeAsset(
        id: String = UUID().uuidString,
        folderId: String,
        name: String = "Asset"
    ) -> AssetRecord {
        AssetRecord(
            id: id,
            folderId: folderId,
            name: name,
            kind: .folder,
            originPath: "/Volumes/Fixture/\(name)",
            registeredAt: Date(),
            registrationMode: .indexed
        )
    }

    private func makeFile(
        id: String = UUID().uuidString,
        assetId: String,
        relativePath: String,
        fileName: String,
        ext: String = "mov",
        sizeBytes: Int64,
        mediaKind: MediaKind = .video,
        clipId: String? = nil,
        xxh64: String? = nil
    ) -> FileRecord {
        FileRecord(
            id: id,
            assetId: assetId,
            relativePath: relativePath,
            fileName: fileName,
            ext: ext,
            sizeBytes: sizeBytes,
            mediaKind: mediaKind,
            clipId: clipId,
            xxh64: xxh64
        )
    }

    private func makeClip(
        id: String = UUID().uuidString,
        assetId: String,
        name: String,
        clipType: ClipType = .imageSequence,
        directoryPath: String = "",
        ext: String = "dng",
        frameCount: Int = 3,
        firstFrame: Int? = nil,
        lastFrame: Int? = nil,
        totalBytes: Int64 = 0
    ) -> ClipRecord {
        ClipRecord(
            id: id, assetId: assetId, name: name, clipType: clipType, directoryPath: directoryPath,
            ext: ext, frameCount: frameCount, firstFrame: firstFrame, lastFrame: lastFrame, totalBytes: totalBytes
        )
    }

    // MARK: 1. Bundle create/open round-trip

    func testBundleCreateOpenRoundTrip() throws {
        let url = makeBundleURL()
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let created = try LibraryBundle.create(at: url)
        XCTAssertEqual(created.name, url.deletingPathExtension().lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.thumbnailsURL.path))

        let rootFolder = try created.dbPool.read { db in try FolderRecord.fetchOne(db, key: "root") }
        XCTAssertEqual(rootFolder?.name, "Library")
        XCTAssertNil(rootFolder?.parentId)

        let reopened = try LibraryBundle.open(url: url)
        XCTAssertEqual(reopened.name, created.name)
        let rootAgain = try reopened.dbPool.read { db in try FolderRecord.fetchOne(db, key: "root") }
        XCTAssertEqual(rootAgain?.id, "root")

        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("offloadlib")
        XCTAssertThrowsError(try LibraryBundle.open(url: missingURL)) { error in
            XCTAssertEqual(error as? LibraryError, .bundleNotFound(missingURL))
        }
    }

    // MARK: 2. Folder CRUD + tree

    func testFolderCRUDAndTree() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let folderA = try queries.createFolder(name: "A", parentId: LibraryBundle.rootFolderID)
        let folderB = try queries.createFolder(name: "B", parentId: folderA.id)
        let asset = makeAsset(folderId: folderB.id, name: "Card 1")
        try insert(asset, in: bundle.dbPool)

        var tree = try queries.folderTree()
        XCTAssertEqual(tree.folder.id, LibraryBundle.rootFolderID)
        XCTAssertEqual(tree.subfolders.count, 1)
        XCTAssertEqual(tree.subfolders[0].folder.name, "A")
        XCTAssertEqual(tree.subfolders[0].subfolders.count, 1)
        XCTAssertEqual(tree.subfolders[0].subfolders[0].folder.name, "B")
        XCTAssertEqual(tree.subfolders[0].subfolders[0].assets.map(\.id), [asset.id])
        XCTAssertEqual(tree.subfolders[0].assets.count, 0)

        try queries.renameFolder(id: folderA.id, to: "A-renamed")
        tree = try queries.folderTree()
        XCTAssertEqual(tree.subfolders[0].folder.name, "A-renamed")

        // B still has the asset in it -> deleting it must fail.
        XCTAssertThrowsError(try queries.deleteFolder(id: folderB.id)) { error in
            XCTAssertEqual(error as? LibraryError, .folderNotEmpty(id: folderB.id))
        }

        // Root can never be deleted.
        XCTAssertThrowsError(try queries.deleteFolder(id: LibraryBundle.rootFolderID)) { error in
            XCTAssertEqual(error as? LibraryError, .cannotDeleteRoot)
        }

        // Remove the asset, then the now-empty leaf folder deletes cleanly.
        try queries.deleteAsset(id: asset.id)
        try queries.deleteFolder(id: folderB.id)

        tree = try queries.folderTree()
        XCTAssertEqual(tree.subfolders[0].subfolders.count, 0)
    }

    // MARK: 3. moveAsset

    func testMoveAssetLeavesFilesUntouched() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let folderA = try queries.createFolder(name: "A", parentId: LibraryBundle.rootFolderID)
        let folderB = try queries.createFolder(name: "B", parentId: LibraryBundle.rootFolderID)
        let asset = makeAsset(folderId: folderA.id, name: "Card 1")
        try insert(asset, in: bundle.dbPool)

        let files = (0..<5).map { i in
            makeFile(assetId: asset.id, relativePath: "clip\(i).mov", fileName: "clip\(i).mov", sizeBytes: 1000)
        }
        for file in files { try insert(file, in: bundle.dbPool) }

        try queries.moveAsset(id: asset.id, toFolder: folderB.id)

        let movedAsset = try bundle.dbPool.read { db in try AssetRecord.fetchOne(db, key: asset.id) }
        XCTAssertEqual(movedAsset?.folderId, folderB.id)

        let filesAfter = try bundle.dbPool.read { db in
            try FileRecord.filter(Column("assetId") == asset.id).fetchAll(db)
        }
        XCTAssertEqual(Set(filesAfter.map(\.id)), Set(files.map(\.id)))
        XCTAssertTrue(filesAfter.allSatisfy { $0.assetId == asset.id })
    }

    // MARK: 4. Cascade delete

    func testDeleteAssetCascadesFilesAndInstances() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Card 1")
        try insert(asset, in: bundle.dbPool)

        let file = makeFile(assetId: asset.id, relativePath: "clip0.mov", fileName: "clip0.mov", sizeBytes: 2000)
        try insert(file, in: bundle.dbPool)

        let instance = FileInstanceRecord(
            id: UUID().uuidString,
            fileId: file.id,
            rootPath: "/Volumes/Dest",
            absolutePath: "/Volumes/Dest/clip0.mov",
            xxh64: "deadbeef",
            verifiedAt: Date(),
            status: .verified
        )
        try insert(instance, in: bundle.dbPool)

        try queries.deleteAsset(id: asset.id)

        let fileCount = try bundle.dbPool.read { db in
            try FileRecord.filter(Column("assetId") == asset.id).fetchCount(db)
        }
        let instanceCount = try bundle.dbPool.read { db in
            try FileInstanceRecord.filter(Column("fileId") == file.id).fetchCount(db)
        }
        XCTAssertEqual(fileCount, 0)
        XCTAssertEqual(instanceCount, 0)
    }

    // MARK: 5. Pagination

    func testFilesPagePaginationAllSortsAndDirections() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let assetA = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Asset A")
        let assetB = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Asset B")
        try insert(assetA, in: bundle.dbPool)
        try insert(assetB, in: bundle.dbPool)

        var allFiles: [FileRecord] = []
        for i in 0..<1000 {
            let assetId = (i % 2 == 0) ? assetA.id : assetB.id
            let name = String(format: "file_%04d.mov", i)
            // Intentionally create ties: size only varies across 37 buckets.
            let size = Int64(i % 37) * 1000
            allFiles.append(
                makeFile(assetId: assetId, relativePath: name, fileName: name, sizeBytes: size)
            )
        }
        try bundle.dbPool.write { db in
            for file in allFiles { try file.insert(db) }
        }

        let assetIds = [assetA.id, assetB.id]

        func fetchAllPages(sort: FileSort) throws -> [FileRecord] {
            var results: [FileRecord] = []
            var anchor: FileAnchor?
            while true {
                let batch = try queries.filesPage(assetIds: assetIds, sort: sort, limit: 100, after: anchor)
                if batch.isEmpty { break }
                results.append(contentsOf: batch)
                anchor = FileAnchor(record: batch.last!, sort: sort)
            }
            return results
        }

        func assertCorrectPage(
            sort: FileSort,
            expectedOrder: (FileRecord, FileRecord) -> Bool
        ) throws {
            let paged = try fetchAllPages(sort: sort)
            XCTAssertEqual(paged.count, allFiles.count, "page union should cover every row exactly once")
            XCTAssertEqual(Set(paged.map(\.id)).count, allFiles.count, "no duplicates across pages")

            let expected = allFiles.sorted(by: expectedOrder)
            XCTAssertEqual(paged.map(\.id), expected.map(\.id), "global ordering (with id tiebreak) must match")
        }

        try assertCorrectPage(sort: .name(ascending: true)) { $0.fileName < $1.fileName }
        try assertCorrectPage(sort: .name(ascending: false)) { $0.fileName > $1.fileName }
        try assertCorrectPage(sort: .size(ascending: true)) {
            $0.sizeBytes != $1.sizeBytes ? $0.sizeBytes < $1.sizeBytes : $0.id < $1.id
        }
        try assertCorrectPage(sort: .size(ascending: false)) {
            $0.sizeBytes != $1.sizeBytes ? $0.sizeBytes > $1.sizeBytes : $0.id > $1.id
        }
    }

    // MARK: 6. aggregate + fileCountAndBytes

    func testAggregateAndFileCountAndBytes() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Mixed")
        try insert(asset, in: bundle.dbPool)

        // 3 videos (2 hashed, 1 not), 2 images (both hashed), 1 audio (not hashed).
        let video1 = makeFile(
            assetId: asset.id, relativePath: "v1.mov", fileName: "v1.mov",
            sizeBytes: 1_000_000, mediaKind: .video, xxh64: "aaaa"
        )
        let video2 = makeFile(
            assetId: asset.id, relativePath: "v2.mov", fileName: "v2.mov",
            sizeBytes: 2_000_000, mediaKind: .video, xxh64: "bbbb"
        )
        let video3 = makeFile(
            assetId: asset.id, relativePath: "v3.mov", fileName: "v3.mov",
            sizeBytes: 500_000, mediaKind: .video, xxh64: nil
        )
        let image1 = makeFile(
            assetId: asset.id, relativePath: "i1.jpg", fileName: "i1.jpg", ext: "jpg",
            sizeBytes: 10_000, mediaKind: .image, xxh64: "cccc"
        )
        let image2 = makeFile(
            assetId: asset.id, relativePath: "i2.jpg", fileName: "i2.jpg", ext: "jpg",
            sizeBytes: 20_000, mediaKind: .image, xxh64: "dddd"
        )
        let audio1 = makeFile(
            assetId: asset.id, relativePath: "a1.wav", fileName: "a1.wav", ext: "wav",
            sizeBytes: 5_000, mediaKind: .audio, xxh64: nil
        )
        let files = [video1, video2, video3, image1, image2, audio1]
        try bundle.dbPool.write { db in
            for file in files { try file.insert(db) }
        }

        // Verified instances for video1 and image1 only.
        for file in [video1, image1] {
            let instance = FileInstanceRecord(
                id: UUID().uuidString,
                fileId: file.id,
                rootPath: "/Volumes/Dest",
                absolutePath: "/Volumes/Dest/\(file.fileName)",
                xxh64: file.xxh64 ?? "0000",
                verifiedAt: Date(),
                status: .verified
            )
            try insert(instance, in: bundle.dbPool)
        }
        // A failed (non-verified) instance for video3, which must not count as verified.
        try insert(
            FileInstanceRecord(
                id: UUID().uuidString,
                fileId: video3.id,
                rootPath: "/Volumes/Dest",
                absolutePath: "/Volumes/Dest/v3.mov",
                xxh64: "eeee",
                verifiedAt: nil,
                status: .failed
            ),
            in: bundle.dbPool
        )

        let expectedTotalBytes = files.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let (count, bytes) = try queries.fileCountAndBytes(assetIds: [asset.id])
        XCTAssertEqual(count, files.count)
        XCTAssertEqual(bytes, expectedTotalBytes)

        let aggregate = try queries.aggregate(assetIds: [asset.id])
        XCTAssertEqual(aggregate.fileCount, files.count)
        XCTAssertEqual(aggregate.totalBytes, expectedTotalBytes)
        XCTAssertEqual(aggregate.countsByMediaKind[.video], 3)
        XCTAssertEqual(aggregate.countsByMediaKind[.image], 2)
        XCTAssertEqual(aggregate.countsByMediaKind[.audio], 1)
        XCTAssertEqual(aggregate.hashedCount, 4) // video1, video2, image1, image2
        XCTAssertEqual(aggregate.verifiedFileCount, 2) // video1, image1

        // Empty selection short-circuits to zero without touching the database.
        let empty = try queries.aggregate(assetIds: [])
        XCTAssertEqual(
            empty,
            SelectionAggregate(fileCount: 0, totalBytes: 0, countsByMediaKind: [:], hashedCount: 0, verifiedFileCount: 0, clipCount: 0)
        )
    }

    // MARK: 7. assetIds(inFolderRecursive:)

    func testAssetIdsInFolderRecursive() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let folderA = try queries.createFolder(name: "A", parentId: LibraryBundle.rootFolderID)
        let folderA1 = try queries.createFolder(name: "A1", parentId: folderA.id)
        let folderOther = try queries.createFolder(name: "Other", parentId: LibraryBundle.rootFolderID)

        let assetRoot = makeAsset(folderId: LibraryBundle.rootFolderID, name: "RootAsset")
        let assetA1 = makeAsset(folderId: folderA1.id, name: "NestedAsset")
        let assetOther = makeAsset(folderId: folderOther.id, name: "OtherAsset")
        try insert(assetRoot, in: bundle.dbPool)
        try insert(assetA1, in: bundle.dbPool)
        try insert(assetOther, in: bundle.dbPool)

        let underA = try queries.assetIds(inFolderRecursive: folderA.id)
        XCTAssertEqual(Set(underA), [assetA1.id])

        let underRoot = try queries.assetIds(inFolderRecursive: LibraryBundle.rootFolderID)
        XCTAssertEqual(Set(underRoot), [assetRoot.id, assetA1.id, assetOther.id])

        let underOther = try queries.assetIds(inFolderRecursive: folderOther.id)
        XCTAssertEqual(Set(underOther), [assetOther.id])
    }

    // MARK: 8. tasksPage + activeJobs/jobHistory

    func testJobsAndTasksQueries() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let now = Date()
        let scheduled = CopyJobRecord(
            id: UUID().uuidString, createdAt: now, label: "Scheduled job",
            state: .scheduled, mode: .offload, sourcePath: "/Volumes/Card1"
        )
        let running = CopyJobRecord(
            id: UUID().uuidString, createdAt: now.addingTimeInterval(1), label: "Running job",
            state: .running, mode: .offload, sourcePath: "/Volumes/Card2"
        )
        let completed = CopyJobRecord(
            id: UUID().uuidString, createdAt: now.addingTimeInterval(2), label: "Completed job",
            state: .completed, mode: .index, sourcePath: "/Volumes/Card3"
        )
        let failed = CopyJobRecord(
            id: UUID().uuidString, createdAt: now.addingTimeInterval(3), label: "Failed job",
            state: .failed, mode: .offload, sourcePath: "/Volumes/Card4"
        )
        for job in [scheduled, running, completed, failed] {
            try insert(job, in: bundle.dbPool)
        }

        let active = try queries.activeJobs()
        XCTAssertEqual(active.map(\.id), [scheduled.id, running.id])

        let history = try queries.jobHistory(limit: 10)
        XCTAssertEqual(history.map(\.id), [failed.id, completed.id])

        let tasks = (0..<12).map { i in
            CopyTaskRecord(
                id: UUID().uuidString,
                jobId: running.id,
                sourcePath: "/Volumes/Card2/clip\(i).mov",
                relativePath: "clip\(i).mov",
                sizeBytes: 1000,
                state: i.isMultiple(of: 2) ? .done : .pending
            )
        }
        try bundle.dbPool.write { db in
            for task in tasks { try task.insert(db) }
        }

        var allTasks: [CopyTaskRecord] = []
        var anchor: String?
        while true {
            let batch = try queries.tasksPage(jobId: running.id, state: nil, limit: 5, after: anchor)
            if batch.isEmpty { break }
            allTasks.append(contentsOf: batch)
            anchor = batch.last?.id
        }
        XCTAssertEqual(Set(allTasks.map(\.id)), Set(tasks.map(\.id)))

        let pendingOnly = try queries.tasksPage(jobId: running.id, state: .pending, limit: 100, after: nil)
        XCTAssertEqual(pendingOnly.count, tasks.filter { $0.state == .pending }.count)
        XCTAssertTrue(pendingOnly.allSatisfy { $0.state == .pending })
    }

    // MARK: 9. verifiedInstanceCounts

    func testVerifiedInstanceCounts() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Mixed")
        try insert(asset, in: bundle.dbPool)

        // fileA: 2 verified instances. fileB: 1 verified + 1 failed (failed must not count).
        // fileC: 1 failed only (0 verified). fileD: no instances at all.
        let fileA = makeFile(assetId: asset.id, relativePath: "a.mov", fileName: "a.mov", sizeBytes: 1000)
        let fileB = makeFile(assetId: asset.id, relativePath: "b.mov", fileName: "b.mov", sizeBytes: 1000)
        let fileC = makeFile(assetId: asset.id, relativePath: "c.mov", fileName: "c.mov", sizeBytes: 1000)
        let fileD = makeFile(assetId: asset.id, relativePath: "d.mov", fileName: "d.mov", sizeBytes: 1000)
        for file in [fileA, fileB, fileC, fileD] { try insert(file, in: bundle.dbPool) }

        func makeInstance(fileId: String, status: FileInstanceStatus) -> FileInstanceRecord {
            FileInstanceRecord(
                id: UUID().uuidString, fileId: fileId, rootPath: "/Volumes/Dest",
                absolutePath: "/Volumes/Dest/\(fileId)", xxh64: "abcd",
                verifiedAt: status == .verified ? Date() : nil, status: status
            )
        }
        try insert(makeInstance(fileId: fileA.id, status: .verified), in: bundle.dbPool)
        try insert(makeInstance(fileId: fileA.id, status: .verified), in: bundle.dbPool)
        try insert(makeInstance(fileId: fileB.id, status: .verified), in: bundle.dbPool)
        try insert(makeInstance(fileId: fileB.id, status: .failed), in: bundle.dbPool)
        try insert(makeInstance(fileId: fileC.id, status: .failed), in: bundle.dbPool)

        let counts = try queries.verifiedInstanceCounts(fileIds: [fileA.id, fileB.id, fileC.id, fileD.id])
        XCTAssertEqual(counts[fileA.id], 2)
        XCTAssertEqual(counts[fileB.id], 1)
        XCTAssertNil(counts[fileC.id]) // 0 verified -> absent
        XCTAssertNil(counts[fileD.id]) // no instances -> absent

        XCTAssertEqual(try queries.verifiedInstanceCounts(fileIds: []), [:])
    }

    // MARK: 10. destinations(jobId:) + hashedTaskCount(jobId:) + asset(id:)

    func testDestinationsHashedTaskCountAndAssetLookup() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Card 1")
        try insert(asset, in: bundle.dbPool)

        let job = CopyJobRecord(
            id: UUID().uuidString, createdAt: Date(), label: "Job", state: .running,
            mode: .offload, sourcePath: "/Volumes/Card1", assetId: asset.id
        )
        try insert(job, in: bundle.dbPool)

        let dest1 = CopyDestinationRecord(id: UUID().uuidString, jobId: job.id, rootPath: "/Volumes/Dest1")
        let dest2 = CopyDestinationRecord(id: UUID().uuidString, jobId: job.id, rootPath: "/Volumes/Dest2")
        try insert(dest1, in: bundle.dbPool)
        try insert(dest2, in: bundle.dbPool)

        let fetchedDestinations = try queries.destinations(jobId: job.id)
        XCTAssertEqual(Set(fetchedDestinations.map(\.rootPath)), ["/Volumes/Dest1", "/Volumes/Dest2"])
        XCTAssertTrue(try queries.destinations(jobId: "nonexistent-job").isEmpty)

        // 2 of 3 tasks have a recorded source hash; the third is still pending.
        let hashedTask1 = CopyTaskRecord(
            id: UUID().uuidString, jobId: job.id, sourcePath: "/Volumes/Card1/a.mov",
            relativePath: "a.mov", sizeBytes: 1000, state: .done, sourceXXH64: "aaaa"
        )
        let hashedTask2 = CopyTaskRecord(
            id: UUID().uuidString, jobId: job.id, sourcePath: "/Volumes/Card1/b.mov",
            relativePath: "b.mov", sizeBytes: 1000, state: .verifying, sourceXXH64: "bbbb"
        )
        let unhashedTask = CopyTaskRecord(
            id: UUID().uuidString, jobId: job.id, sourcePath: "/Volumes/Card1/c.mov",
            relativePath: "c.mov", sizeBytes: 1000, state: .pending
        )
        for task in [hashedTask1, hashedTask2, unhashedTask] { try insert(task, in: bundle.dbPool) }

        XCTAssertEqual(try queries.hashedTaskCount(jobId: job.id), 2)

        let fetchedAsset = try queries.asset(id: asset.id)
        XCTAssertEqual(fetchedAsset?.id, asset.id)
        XCTAssertEqual(fetchedAsset?.name, "Card 1")
        XCTAssertNil(try queries.asset(id: "nonexistent-asset"))
    }

    // MARK: 11. V2-M1 — clipsPage pagination

    func testClipsPagePagination() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let assetA = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Asset A")
        let assetB = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Asset B")
        try insert(assetA, in: bundle.dbPool)
        try insert(assetB, in: bundle.dbPool)

        var allClips: [ClipRecord] = []
        for i in 0..<250 {
            let assetId = (i % 2 == 0) ? assetA.id : assetB.id
            // Intentional name ties across 10 buckets, so pagination must
            // tie-break by id, same discipline as `filesPage`'s (column, id).
            let name = "Clip_\(i % 10)"
            allClips.append(makeClip(assetId: assetId, name: name, frameCount: 3 + i))
        }
        try bundle.dbPool.write { db in
            for clip in allClips { try clip.insert(db) }
        }

        let assetIds = [assetA.id, assetB.id]
        var paged: [ClipRecord] = []
        var anchor: ClipAnchor?
        while true {
            let batch = try queries.clipsPage(assetIds: assetIds, limit: 40, after: anchor)
            if batch.isEmpty { break }
            paged.append(contentsOf: batch)
            anchor = ClipAnchor(record: batch.last!)
        }

        XCTAssertEqual(paged.count, allClips.count, "page union should cover every row exactly once")
        XCTAssertEqual(Set(paged.map(\.id)).count, allClips.count, "no duplicates across pages")

        let expectedOrder = allClips.sorted { $0.name != $1.name ? $0.name < $1.name : $0.id < $1.id }
        XCTAssertEqual(paged.map(\.id), expectedOrder.map(\.id), "global (name, id) ordering must match")

        XCTAssertTrue(try queries.clipsPage(assetIds: [], limit: 10, after: nil).isEmpty)
    }

    // MARK: 12. V2-M1 — filesPage's clipId tri-state filter

    func testFilesPageClipFilterTriState() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Card")
        try insert(asset, in: bundle.dbPool)

        let clipA = makeClip(assetId: asset.id, name: "ClipA", frameCount: 3)
        let clipB = makeClip(assetId: asset.id, name: "ClipB", frameCount: 2)
        try insert(clipA, in: bundle.dbPool)
        try insert(clipB, in: bundle.dbPool)

        let clipAFiles = (0..<3).map { i in
            makeFile(
                assetId: asset.id, relativePath: "a\(i).dng", fileName: "a\(i).dng", ext: "dng",
                sizeBytes: 100, mediaKind: .image, clipId: clipA.id
            )
        }
        let clipBFiles = (0..<2).map { i in
            makeFile(
                assetId: asset.id, relativePath: "b\(i).dng", fileName: "b\(i).dng", ext: "dng",
                sizeBytes: 100, mediaKind: .image, clipId: clipB.id
            )
        }
        let looseFiles = (0..<4).map { i in
            makeFile(assetId: asset.id, relativePath: "loose\(i).mov", fileName: "loose\(i).mov", sizeBytes: 100)
        }
        try bundle.dbPool.write { db in
            for file in clipAFiles + clipBFiles + looseFiles { try file.insert(db) }
        }

        // .any (the default) — unchanged v1 behavior: every file.
        let any = try queries.filesPage(assetIds: [asset.id], sort: .name(ascending: true), limit: 100, after: nil)
        XCTAssertEqual(any.count, 9)

        // .equals(clipA.id) — only clip A's 3 members.
        let equalsA = try queries.filesPage(
            assetIds: [asset.id], sort: .name(ascending: true), limit: 100, after: nil, clipFilter: .equals(clipA.id)
        )
        XCTAssertEqual(Set(equalsA.map(\.id)), Set(clipAFiles.map(\.id)))

        // .isNull — only the 4 loose files.
        let isNull = try queries.filesPage(
            assetIds: [asset.id], sort: .name(ascending: true), limit: 100, after: nil, clipFilter: .isNull
        )
        XCTAssertEqual(Set(isNull.map(\.id)), Set(looseFiles.map(\.id)))
    }

    // MARK: 13. V2-M1 — aggregate's clipCount

    func testAggregateClipCount() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Card")
        try insert(asset, in: bundle.dbPool)
        let otherAsset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Other")
        try insert(otherAsset, in: bundle.dbPool)

        try bundle.dbPool.write { db in
            try makeClip(assetId: asset.id, name: "Clip1").insert(db)
            try makeClip(assetId: asset.id, name: "Clip2").insert(db)
            try makeClip(assetId: otherAsset.id, name: "OtherClip").insert(db)
        }

        let aggregate = try queries.aggregate(assetIds: [asset.id])
        XCTAssertEqual(aggregate.clipCount, 2)

        let combined = try queries.aggregate(assetIds: [asset.id, otherAsset.id])
        XCTAssertEqual(combined.clipCount, 3)
    }

    // MARK: 14. V2-M1 — middleFrameFile

    func testMiddleFrameFile() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Card")
        try insert(asset, in: bundle.dbPool)
        let clip = makeClip(assetId: asset.id, name: "Seq", frameCount: 3)
        try insert(clip, in: bundle.dbPool)

        var pendingMiddle = makeFile(
            assetId: asset.id, relativePath: "seq.0002.dng", fileName: "seq.0002.dng", ext: "dng",
            sizeBytes: 100, mediaKind: .image, clipId: clip.id
        )
        pendingMiddle.thumbState = .pending
        var unsupported1 = makeFile(
            assetId: asset.id, relativePath: "seq.0001.dng", fileName: "seq.0001.dng", ext: "dng",
            sizeBytes: 100, mediaKind: .image, clipId: clip.id
        )
        unsupported1.thumbState = .unsupported
        var unsupported2 = makeFile(
            assetId: asset.id, relativePath: "seq.0003.dng", fileName: "seq.0003.dng", ext: "dng",
            sizeBytes: 100, mediaKind: .image, clipId: clip.id
        )
        unsupported2.thumbState = .unsupported

        try bundle.dbPool.write { db in
            try pendingMiddle.insert(db)
            try unsupported1.insert(db)
            try unsupported2.insert(db)
        }

        let found = try queries.middleFrameFile(clipId: clip.id)
        XCTAssertEqual(found?.id, pendingMiddle.id)

        XCTAssertNil(try queries.middleFrameFile(clipId: "nonexistent-clip"))
    }

    // MARK: 15. V2-M2 — `v3` migration: asset.cameraVendor / asset.reelName

    func testAssetCameraVendorAndReelNameColumns() throws {
        let bundle = try makeBundle()

        // A pre-existing-style insert (as `makeAsset` produces, with no
        // vendor/reel passed) must still succeed after the `v3` ALTER ADD
        // COLUMN, and read back `nil` for both new columns.
        let plainAsset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Plain")
        try insert(plainAsset, in: bundle.dbPool)

        let fetchedPlain = try bundle.dbPool.read { db in try AssetRecord.fetchOne(db, key: plainAsset.id) }
        XCTAssertNil(fetchedPlain?.cameraVendor)
        XCTAssertNil(fetchedPlain?.reelName)

        // A card asset with both new columns populated round-trips correctly.
        let cardAsset = AssetRecord(
            id: UUID().uuidString,
            folderId: LibraryBundle.rootFolderID,
            name: "Card",
            kind: .cameraCard,
            originPath: "/Volumes/A001",
            registeredAt: Date(),
            registrationMode: .offload,
            cameraVendor: .arri,
            reelName: "C001R25P"
        )
        try insert(cardAsset, in: bundle.dbPool)

        let fetchedCard = try bundle.dbPool.read { db in try AssetRecord.fetchOne(db, key: cardAsset.id) }
        XCTAssertEqual(fetchedCard?.kind, .cameraCard)
        XCTAssertEqual(fetchedCard?.cameraVendor, .arri)
        XCTAssertEqual(fetchedCard?.reelName, "C001R25P")
    }

    // MARK: 16. V2-M3 — `v4` migration: copyJob rebuild + fileHash + extraHashes

    /// Builds a v3-shaped database (migrated only up to "v3", i.e. before
    /// `copyJob` gained `hashAlgos`/`verifyMode` and its widened `mode`
    /// CHECK), inserts a v3-shaped `copyJob` row by hand, then migrates the
    /// rest of the way to "v4" — the standard create-copy-drop-rename table
    /// rebuild SQLite's missing `ALTER ... CHECK` forces. The pre-existing
    /// row must survive with the new columns defaulted, and the widened
    /// CHECK must now accept `'verify'`/`'mhlVerify'`.
    func testV3ToV4MigrationRebuildsCopyJobPreservingRowsAndWidensCheck() throws {
        let url = makeBundleURL()
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let dbURL = url.appendingPathComponent("library.sqlite", isDirectory: false)
        let dbPool = try DatabasePool(path: dbURL.path)

        try Migrations.makeMigrator().migrate(dbPool, upTo: "v3")

        let preExistingJobId = UUID().uuidString
        let createdAt = Date()
        try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO copyJob (
                    id, createdAt, label, state, mode, sourcePath, sourceVolumeUUID, assetId,
                    bytesTotal, bytesDone, filesTotal, filesDone, startedAt, finishedAt, errorSummary
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    preExistingJobId, createdAt, "Pre-v4 job", "completed", "offload", "/Volumes/Card1", nil, nil,
                    1000, 1000, 1, 1, createdAt, createdAt, nil,
                ]
            )
        }

        // A v3-shaped `mode` value the pre-widened CHECK would have rejected
        // must not be insertable yet — sanity-checking that we really are
        // still on "v3" before migrating further.
        XCTAssertThrowsError(try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO copyJob (id, createdAt, label, state, mode, sourcePath, bytesTotal, bytesDone, filesTotal, filesDone)
                VALUES (?, ?, ?, ?, ?, ?, 0, 0, 0, 0)
                """,
                arguments: [UUID().uuidString, Date(), "should fail", "scheduled", "verify", "/Volumes/X"]
            )
        })

        // Now migrate the rest of the way (through "v4").
        try Migrations.makeMigrator().migrate(dbPool)

        let migratedJob = try dbPool.read { db in try CopyJobRecord.fetchOne(db, key: preExistingJobId) }
        XCTAssertEqual(migratedJob?.label, "Pre-v4 job")
        XCTAssertEqual(migratedJob?.state, .completed)
        XCTAssertEqual(migratedJob?.mode, .offload)
        XCTAssertEqual(migratedJob?.bytesTotal, 1000)
        XCTAssertEqual(migratedJob?.hashAlgos, "xxh64", "pre-existing rows must default to xxh64-only")
        XCTAssertEqual(migratedJob?.verifyMode, .standard, "pre-existing rows must default to standard verify")

        // The widened CHECK now accepts 'verify'/'mhlVerify'.
        try dbPool.write { db in
            try CopyJobRecord(
                id: UUID().uuidString, createdAt: Date(), label: "verify job", state: .scheduled,
                mode: .verify, sourcePath: "/Volumes/Card1"
            ).insert(db)
            try CopyJobRecord(
                id: UUID().uuidString, createdAt: Date(), label: "mhl verify job", state: .scheduled,
                mode: .mhlVerify, sourcePath: "/Volumes/Card1"
            ).insert(db)
        }

        // A still-invalid `mode` must still be rejected — the CHECK widened,
        // it didn't disappear.
        XCTAssertThrowsError(try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO copyJob (id, createdAt, label, state, mode, sourcePath, bytesTotal, bytesDone, filesTotal, filesDone)
                VALUES (?, ?, ?, ?, ?, ?, 0, 0, 0, 0)
                """,
                arguments: [UUID().uuidString, Date(), "bogus", "scheduled", "bogus-mode", "/x"]
            )
        })

        // `fileHash` exists with the expected shape, and `copyTask`/
        // `fileInstance` both gained `extraHashes`.
        try dbPool.write { db in
            try FolderRecord(id: LibraryBundle.rootFolderID, parentId: nil, name: "Library").insert(db)
        }
        let asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Asset")
        try insert(asset, in: dbPool)
        let file = makeFile(assetId: asset.id, relativePath: "a.mov", fileName: "a.mov", sizeBytes: 10)
        try insert(file, in: dbPool)

        try insert(FileHashRecord(fileId: file.id, algo: "md5", value: "deadbeef", hashedAt: Date()), in: dbPool)
        let fetchedHash = try dbPool.read { db in
            try FileHashRecord.fetchOne(db, key: ["fileId": file.id, "algo": "md5"])
        }
        XCTAssertEqual(fetchedHash?.value, "deadbeef")

        let task = CopyTaskRecord(
            id: UUID().uuidString, jobId: preExistingJobId, fileId: file.id, sourcePath: "/x/a.mov",
            relativePath: "a.mov", sizeBytes: 10, state: .done, extraHashes: "{\"md5\":\"deadbeef\"}"
        )
        try insert(task, in: dbPool)
        let fetchedTask = try dbPool.read { db in try CopyTaskRecord.fetchOne(db, key: task.id) }
        XCTAssertEqual(fetchedTask?.extraHashes, "{\"md5\":\"deadbeef\"}")

        let instance = FileInstanceRecord(
            id: UUID().uuidString, fileId: file.id, rootPath: "/Volumes/Dest", absolutePath: "/Volumes/Dest/a.mov",
            xxh64: "abcd", status: .verified, extraHashes: "{\"md5\":\"deadbeef\"}"
        )
        try insert(instance, in: dbPool)
        let fetchedInstance = try dbPool.read { db in try FileInstanceRecord.fetchOne(db, key: instance.id) }
        XCTAssertEqual(fetchedInstance?.extraHashes, "{\"md5\":\"deadbeef\"}")

        // A `fileInstance` inserted without `extraHashes` (the default) reads
        // back `nil`, same "ADD COLUMN defaults absent" discipline as v2/v3.
        let plainInstance = FileInstanceRecord(
            id: UUID().uuidString, fileId: file.id, rootPath: "/Volumes/Dest2", absolutePath: "/Volumes/Dest2/a.mov",
            xxh64: "abcd", status: .verified
        )
        try insert(plainInstance, in: dbPool)
        let fetchedPlainInstance = try dbPool.read { db in try FileInstanceRecord.fetchOne(db, key: plainInstance.id) }
        XCTAssertNil(fetchedPlainInstance?.extraHashes)
    }

    // MARK: 17. V2-M5 — `v5` migration: copyJob + copyDestination rebuild

    /// Builds a v4-shaped database (migrated only up to "v4", i.e. before
    /// `copyJob` gained `maxRetries`/`preserveAttributes`/`filterJSON`/
    /// `ejectSourceWhenDone` and `copyDestination` gained `status`), inserts
    /// v4-shaped rows by hand, then migrates the rest of the way to "v5" —
    /// the standard create-copy-drop-rename rebuild both tables need since
    /// `preserveAttributes`/`status` are CHECK'd columns SQLite can't add via
    /// a plain `ALTER ... ADD COLUMN`. Both pre-existing rows must survive
    /// with the new columns defaulted, and both new/widened CHECKs must be
    /// enforced, not merely absent.
    func testV4ToV5MigrationRebuildsCopyJobAndCopyDestinationPreservingRowsWithDefaults() throws {
        let url = makeBundleURL()
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let dbURL = url.appendingPathComponent("library.sqlite", isDirectory: false)
        let dbPool = try DatabasePool(path: dbURL.path)

        try Migrations.makeMigrator().migrate(dbPool, upTo: "v4")

        let preExistingJobId = UUID().uuidString
        let preExistingDestId = UUID().uuidString
        let createdAt = Date()
        try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO copyJob (
                    id, createdAt, label, state, mode, sourcePath, sourceVolumeUUID, assetId,
                    bytesTotal, bytesDone, filesTotal, filesDone, startedAt, finishedAt, errorSummary,
                    hashAlgos, verifyMode
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    preExistingJobId, createdAt, "Pre-v5 job", "completed", "offload", "/Volumes/Card1", nil, nil,
                    1000, 1000, 1, 1, createdAt, createdAt, nil, "xxh64", "standard",
                ]
            )
            try db.execute(
                sql: "INSERT INTO copyDestination (id, jobId, rootPath, volumeUUID) VALUES (?, ?, ?, ?)",
                arguments: [preExistingDestId, preExistingJobId, "/Volumes/Dest1", nil]
            )
        }

        // Sanity: still really on "v4" — neither new column exists yet.
        XCTAssertThrowsError(try dbPool.read { db in try Row.fetchAll(db, sql: "SELECT preserveAttributes FROM copyJob") })
        XCTAssertThrowsError(try dbPool.read { db in try Row.fetchAll(db, sql: "SELECT status FROM copyDestination") })

        // Now migrate the rest of the way (through "v5").
        try Migrations.makeMigrator().migrate(dbPool)

        let migratedJob = try dbPool.read { db in try CopyJobRecord.fetchOne(db, key: preExistingJobId) }
        XCTAssertEqual(migratedJob?.label, "Pre-v5 job")
        XCTAssertEqual(migratedJob?.state, .completed)
        XCTAssertEqual(migratedJob?.hashAlgos, "xxh64")
        XCTAssertEqual(migratedJob?.maxRetries, 1, "pre-existing rows must default to no automatic retries")
        XCTAssertEqual(migratedJob?.preserveAttributes, .datesPerms, "pre-existing rows must default to datesPerms")
        XCTAssertNil(migratedJob?.filterJSON, "pre-existing rows must default to no filter")
        XCTAssertEqual(migratedJob?.ejectSourceWhenDone, false)

        let migratedDest = try dbPool.read { db in try CopyDestinationRecord.fetchOne(db, key: preExistingDestId) }
        XCTAssertEqual(migratedDest?.rootPath, "/Volumes/Dest1")
        XCTAssertEqual(migratedDest?.status, .pending, "pre-existing destination rows must default to pending")

        // The new CHECKs accept every valid value...
        try dbPool.write { db in
            try CopyJobRecord(
                id: UUID().uuidString, createdAt: Date(), label: "full attrs", state: .scheduled,
                mode: .offload, sourcePath: "/Volumes/Card1", maxRetries: 3, preserveAttributes: .full,
                filterJSON: "{\"include\":[],\"exclude\":[],\"skipHidden\":true}", ejectSourceWhenDone: true
            ).insert(db)
            try CopyDestinationRecord(
                id: UUID().uuidString, jobId: preExistingJobId, rootPath: "/Volumes/Dest2", status: .failed
            ).insert(db)
        }

        // ...and reject an invalid one — the CHECK is enforced, not merely absent.
        XCTAssertThrowsError(try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO copyJob (
                    id, createdAt, label, state, mode, sourcePath, bytesTotal, bytesDone, filesTotal, filesDone,
                    hashAlgos, verifyMode, maxRetries, preserveAttributes, ejectSourceWhenDone
                ) VALUES (?, ?, ?, ?, ?, ?, 0, 0, 0, 0, 'xxh64', 'standard', 1, 'bogus', 0)
                """,
                arguments: [UUID().uuidString, Date(), "bad", "scheduled", "offload", "/x"]
            )
        })
        XCTAssertThrowsError(try dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO copyDestination (id, jobId, rootPath, status) VALUES (?, ?, ?, ?)",
                arguments: [UUID().uuidString, preExistingJobId, "/Volumes/Dest3", "bogus"]
            )
        })
    }

    // MARK: V2-M7 — v5 -> v6 migration (preset table)

    /// A populated "v5" database (every table up through `V2-M5`'s
    /// `copyDestination` rebuild, with real rows in it) must migrate to "v6"
    /// cleanly: every pre-existing row survives untouched, and the new
    /// `preset` table exists and is immediately usable.
    func testV5ToV6MigrationAddsPresetTableWithoutTouchingExistingRows() throws {
        let url = makeBundleURL()
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let dbURL = url.appendingPathComponent("library.sqlite", isDirectory: false)
        let dbPool = try DatabasePool(path: dbURL.path)

        try Migrations.makeMigrator().migrate(dbPool, upTo: "v5")

        let rootFolderId = "root"
        let assetId = UUID().uuidString
        let jobId = UUID().uuidString
        try dbPool.write { db in
            try FolderRecord(id: rootFolderId, parentId: nil, name: "Library", sortOrder: 0).insert(db)
            try AssetRecord(
                id: assetId, folderId: rootFolderId, name: "Card1", kind: .folder,
                originPath: "/Volumes/Card1", registeredAt: Date(), registrationMode: .indexed
            ).insert(db)
            // Raw SQL, not `CopyJobRecord.insert`: the record always mirrors
            // the LATEST schema (e.g. v7's `isStaging`), which a v5 table lacks.
            try db.execute(
                sql: """
                    INSERT INTO copyJob (id, createdAt, label, state, mode, sourcePath, assetId)
                    VALUES (?, ?, 'Pre-v6 job', 'completed', 'offload', '/Volumes/Card1', ?)
                    """,
                arguments: [jobId, Date(), assetId]
            )
        }

        // Sanity: still really on "v5" — the `preset` table doesn't exist yet.
        XCTAssertThrowsError(try dbPool.read { db in try Row.fetchAll(db, sql: "SELECT * FROM preset") })

        // Migrate the rest of the way (through "v6").
        try Migrations.makeMigrator().migrate(dbPool)

        // Pre-existing rows are untouched.
        let migratedJob = try dbPool.read { db in try CopyJobRecord.fetchOne(db, key: jobId) }
        XCTAssertEqual(migratedJob?.label, "Pre-v6 job")
        XCTAssertEqual(migratedJob?.state, .completed)
        let migratedAsset = try dbPool.read { db in try AssetRecord.fetchOne(db, key: assetId) }
        XCTAssertEqual(migratedAsset?.name, "Card1")

        // The new `preset` table exists, defaults correctly, and enforces
        // its own CHECK/UNIQUE constraints.
        try dbPool.write { db in
            try PresetRecord(
                id: UUID().uuidString, name: "My Preset", destinationsJSON: "[]", createdAt: Date()
            ).insert(db)
        }
        let presetCount = try dbPool.read { db in try PresetRecord.fetchCount(db) }
        XCTAssertEqual(presetCount, 1)
        let preset = try dbPool.read { db in try PresetRecord.fetchOne(db, key: ["name": "My Preset"]) }
        XCTAssertEqual(preset?.hashAlgosCSV, "xxh64", "hashAlgosCSV must default to xxh64")
        XCTAssertEqual(preset?.verifyMode, .standard, "verifyMode must default to standard")
        XCTAssertEqual(preset?.labelTemplate, "")
        XCTAssertEqual(preset?.subfolderTemplate, "")

        XCTAssertThrowsError(try dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO preset (id, name, destinationsJSON, createdAt) VALUES (?, ?, ?, ?)",
                arguments: [UUID().uuidString, "My Preset", "[]", Date()]
            )
        }, "the `name` column's UNIQUE constraint must be enforced")

        XCTAssertThrowsError(try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO preset (id, name, destinationsJSON, verifyMode, createdAt)
                VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [UUID().uuidString, "Bad Preset", "[]", "bogus", Date()]
            )
        }, "the `verifyMode` CHECK must be enforced")
    }

    // MARK: V2-M7 — preset CRUD

    private func makePreset(
        id: String = UUID().uuidString,
        name: String,
        destinationsJSON: String = "[\"/Volumes/DestA\"]",
        labelTemplate: String = "{reel} {date}",
        subfolderTemplate: String = "{reel}",
        hashAlgosCSV: String = "xxh64,md5",
        verifyMode: VerifyMode = .standard
    ) -> PresetRecord {
        PresetRecord(
            id: id, name: name, destinationsJSON: destinationsJSON, labelTemplate: labelTemplate,
            subfolderTemplate: subfolderTemplate, hashAlgosCSV: hashAlgosCSV, verifyMode: verifyMode,
            createdAt: Date()
        )
    }

    func testSavePresetFetchAndDelete() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        XCTAssertTrue(try queries.presets().isEmpty)

        let presetA = makePreset(name: "Bravo")
        let presetB = makePreset(name: "Alpha")
        try queries.savePreset(presetA)
        try queries.savePreset(presetB)

        // Alphabetical by name, per `presets()`'s documented order.
        let fetched = try queries.presets()
        XCTAssertEqual(fetched.map(\.name), ["Alpha", "Bravo"])
        XCTAssertEqual(fetched.first?.destinationsJSON, "[\"/Volumes/DestA\"]")
        XCTAssertEqual(fetched.first?.hashAlgosCSV, "xxh64,md5")

        try queries.deletePreset(id: presetA.id)
        XCTAssertEqual(try queries.presets().map(\.name), ["Alpha"])
    }

    /// `name` is UNIQUE — saving a second preset under an already-used name
    /// must throw rather than silently overwrite the first.
    func testSavePresetRejectsDuplicateName() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        try queries.savePreset(makePreset(name: "Same Name"))
        XCTAssertThrowsError(try queries.savePreset(makePreset(name: "Same Name")))
        XCTAssertEqual(try queries.presets().count, 1)
    }

    // MARK: V2-M7 — assetExists(originVolumeUUID:)

    func testAssetExistsOriginVolumeUUID() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        XCTAssertFalse(try queries.assetExists(originVolumeUUID: "UUID-1"))

        var asset = makeAsset(folderId: LibraryBundle.rootFolderID, name: "Card")
        asset.originVolumeUUID = "UUID-1"
        try insert(asset, in: bundle.dbPool)

        XCTAssertTrue(try queries.assetExists(originVolumeUUID: "UUID-1"))
        XCTAssertFalse(try queries.assetExists(originVolumeUUID: "UUID-2"), "a different volume UUID must not match")
    }
}
