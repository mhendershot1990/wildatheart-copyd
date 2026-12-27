import XCTest
import GRDB
@testable import LibraryKit

/// V2-M6: report data gathering + PDF/CSV/ALE builders. These live in
/// `LibraryKit` (not the `Offload` app target) specifically so they're
/// testable here — see `PDFReportRenderer`/`CSVExporter`/`ALEExporter`'s docs.
final class ReportingTests: XCTestCase {
    // MARK: - Fixture plumbing (mirrors LibraryKitTests' own helpers, kept
    // local since those are `private` to that file)

    private func makeBundleURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("offloadlib")
    }

    private func makeBundle() throws -> LibraryBundle {
        let url = makeBundleURL()
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try LibraryBundle.create(at: url)
    }

    private func makeTempFileURL(ext: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func insert<T: PersistableRecord>(_ record: T, in pool: DatabasePool) throws {
        try pool.write { db in try record.insert(db) }
    }

    // MARK: - The ~120-file / 2-clip / job fixture

    private struct JobFixture {
        let asset: AssetRecord
        let clipA: ClipRecord
        let clipB: ClipRecord
        let allFiles: [FileRecord]
        let looseVideoFiles: [FileRecord]
        let looseImageFiles: [FileRecord]
        let commaNamedFile: FileRecord
        let job: CopyJobRecord
        let destinations: [CopyDestinationRecord]
        let tasks: [CopyTaskRecord]
        let failedTasks: [CopyTaskRecord]
    }

    /// Builds: 1 asset, clip A (50 image-sequence frames), clip B (30 R3D
    /// parts), 40 loose files (20 video incl. one comma-in-name, 10 image,
    /// 10 audio) — 120 files total, matching the milestone's "~120 files
    /// across 2 clips + loose files" fixture spec — plus `fileHash`/
    /// `fileInstance` rows for a subset, and a completed offload job with 2
    /// destinations and one `copyTask` per file (3 of them left `.failed`
    /// with an error message, for the error-list section).
    private func makeJobFixture(bundle: LibraryBundle) throws -> JobFixture {
        let asset = AssetRecord(
            id: UUID().uuidString, folderId: LibraryBundle.rootFolderID, name: "Report Fixture",
            kind: .cameraCard, originPath: "/Volumes/Fixture", registeredAt: Date(), registrationMode: .offload,
            cameraVendor: .arri, reelName: "A001"
        )
        try insert(asset, in: bundle.dbPool)

        let clipA = ClipRecord(
            id: UUID().uuidString, assetId: asset.id, name: "A001C001", clipType: .imageSequence,
            directoryPath: "A001C001", ext: "dng", frameCount: 50, firstFrame: 1, lastFrame: 50, totalBytes: 50_000
        )
        let clipB = ClipRecord(
            id: UUID().uuidString, assetId: asset.id, name: "B001C001", clipType: .redClip,
            directoryPath: "B001C001.RDC", ext: "R3D", frameCount: 30, totalBytes: 150_000
        )
        try insert(clipA, in: bundle.dbPool)
        try insert(clipB, in: bundle.dbPool)

        var allFiles: [FileRecord] = []

        for i in 1...50 {
            allFiles.append(FileRecord(
                id: UUID().uuidString, assetId: asset.id,
                relativePath: "A001C001/A001C001_\(String(format: "%04d", i)).dng",
                fileName: "A001C001_\(String(format: "%04d", i)).dng", ext: "dng", sizeBytes: 1000,
                mediaKind: .image, clipId: clipA.id, xxh64: "a\(i)"
            ))
        }
        for i in 1...30 {
            allFiles.append(FileRecord(
                id: UUID().uuidString, assetId: asset.id,
                relativePath: "B001C001.RDC/B001C001_\(String(format: "%03d", i)).R3D",
                fileName: "B001C001_\(String(format: "%03d", i)).R3D", ext: "R3D", sizeBytes: 5000,
                mediaKind: .video, clipId: clipB.id, xxh64: "b\(i)"
            ))
        }

        var looseVideoFiles: [FileRecord] = []
        for i in 1...20 {
            let name = i == 1 ? "loose_video_01, take2.mov" : "loose_video_\(String(format: "%02d", i)).mov"
            looseVideoFiles.append(FileRecord(
                id: UUID().uuidString, assetId: asset.id, relativePath: name, fileName: name, ext: "mov",
                sizeBytes: 2000, mediaKind: .video, xxh64: "v\(i)",
                durationSec: 10, codec: "h264", resolution: "1920x1080", timecode: "01:00:00:00"
            ))
        }
        var looseImageFiles: [FileRecord] = []
        for i in 1...10 {
            let name = "loose_image_\(String(format: "%02d", i)).jpg"
            looseImageFiles.append(FileRecord(
                id: UUID().uuidString, assetId: asset.id, relativePath: name, fileName: name, ext: "jpg",
                sizeBytes: 500, mediaKind: .image, xxh64: "i\(i)"
            ))
        }
        var looseAudioFiles: [FileRecord] = []
        for i in 1...10 {
            let name = "loose_audio_\(String(format: "%02d", i)).wav"
            looseAudioFiles.append(FileRecord(
                id: UUID().uuidString, assetId: asset.id, relativePath: name, fileName: name, ext: "wav",
                sizeBytes: 300, mediaKind: .audio, xxh64: "au\(i)"
            ))
        }
        allFiles.append(contentsOf: looseVideoFiles)
        allFiles.append(contentsOf: looseImageFiles)
        allFiles.append(contentsOf: looseAudioFiles)
        XCTAssertEqual(allFiles.count, 120)

        try bundle.dbPool.write { db in
            for file in allFiles { try file.insert(db) }
        }

        // fileHash rows for a subset.
        for file in allFiles.prefix(5) {
            try insert(FileHashRecord(fileId: file.id, algo: "md5", value: "md5_\(file.id.prefix(8))", hashedAt: Date()), in: bundle.dbPool)
        }
        for file in allFiles.prefix(3) {
            try insert(FileHashRecord(fileId: file.id, algo: "sha1", value: "sha1_\(file.id.prefix(8))", hashedAt: Date()), in: bundle.dbPool)
        }

        // Verified fileInstance rows for a subset (2 instances for the first 3).
        for file in allFiles.prefix(3) {
            for n in 0..<2 {
                try insert(
                    FileInstanceRecord(
                        id: UUID().uuidString, fileId: file.id, rootPath: "/Volumes/Dest\(n)",
                        absolutePath: "/Volumes/Dest\(n)/\(file.relativePath)", xxh64: file.xxh64 ?? "",
                        verifiedAt: Date(), status: .verified
                    ),
                    in: bundle.dbPool
                )
            }
        }

        // Job + 2 destinations + one task per file.
        let job = CopyJobRecord(
            id: UUID().uuidString, createdAt: Date(), label: "Report Job", state: .completed, mode: .offload,
            sourcePath: asset.originPath, assetId: asset.id,
            bytesTotal: allFiles.reduce(0) { $0 + $1.sizeBytes }, bytesDone: allFiles.reduce(0) { $0 + $1.sizeBytes },
            filesTotal: allFiles.count, filesDone: allFiles.count, hashAlgos: "xxh64,md5", verifyMode: .standard
        )
        try insert(job, in: bundle.dbPool)

        let dest1 = CopyDestinationRecord(id: UUID().uuidString, jobId: job.id, rootPath: "/Volumes/Dest0", status: .completed)
        let dest2 = CopyDestinationRecord(id: UUID().uuidString, jobId: job.id, rootPath: "/Volumes/Dest1", status: .completed)
        try insert(dest1, in: bundle.dbPool)
        try insert(dest2, in: bundle.dbPool)
        let destinations = [dest1, dest2]

        var tasks: [CopyTaskRecord] = []
        var failedTasks: [CopyTaskRecord] = []
        for (index, file) in allFiles.enumerated() {
            let isFailed = index >= allFiles.count - 3
            let extraHashes = index < 5 ? "{\"md5\":\"md5_\(file.id.prefix(8))\"}" : nil
            let task = CopyTaskRecord(
                id: UUID().uuidString, jobId: job.id, fileId: file.id, sourcePath: "/Volumes/Fixture/\(file.relativePath)",
                relativePath: file.relativePath, sizeBytes: file.sizeBytes, state: isFailed ? .failed : .done,
                sourceXXH64: file.xxh64, errorMessage: isFailed ? "read error" : nil, extraHashes: extraHashes
            )
            tasks.append(task)
            if isFailed { failedTasks.append(task) }
        }
        try bundle.dbPool.write { db in
            for task in tasks { try task.insert(db) }
        }

        // copyTaskDestination rows: every non-failed task verified at both destinations.
        try bundle.dbPool.write { db in
            for task in tasks where task.state == .done {
                for dest in destinations {
                    try CopyTaskDestinationRecord(taskId: task.id, destinationId: dest.id, state: .verified, destXXH64: task.sourceXXH64)
                        .insert(db)
                }
            }
        }

        return JobFixture(
            asset: asset, clipA: clipA, clipB: clipB, allFiles: allFiles,
            looseVideoFiles: looseVideoFiles, looseImageFiles: looseImageFiles,
            commaNamedFile: looseVideoFiles[0], job: job, destinations: destinations, tasks: tasks, failedTasks: failedTasks
        )
    }

    // MARK: 1. fileHashes(fileIds:) batched query

    func testFileHashesBatchedQuery() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)
        let asset = AssetRecord(
            id: UUID().uuidString, folderId: LibraryBundle.rootFolderID, name: "Asset", kind: .folder,
            originPath: "/Volumes/X", registeredAt: Date(), registrationMode: .indexed
        )
        try insert(asset, in: bundle.dbPool)

        let fileA = FileRecord(
            id: UUID().uuidString, assetId: asset.id, relativePath: "a.mov", fileName: "a.mov",
            ext: "mov", sizeBytes: 100, mediaKind: .video
        )
        let fileB = FileRecord(
            id: UUID().uuidString, assetId: asset.id, relativePath: "b.mov", fileName: "b.mov",
            ext: "mov", sizeBytes: 100, mediaKind: .video
        )
        let fileC = FileRecord(
            id: UUID().uuidString, assetId: asset.id, relativePath: "c.mov", fileName: "c.mov",
            ext: "mov", sizeBytes: 100, mediaKind: .video
        )
        for file in [fileA, fileB, fileC] { try insert(file, in: bundle.dbPool) }

        try insert(FileHashRecord(fileId: fileA.id, algo: "md5", value: "aaaa", hashedAt: Date()), in: bundle.dbPool)
        try insert(FileHashRecord(fileId: fileA.id, algo: "sha1", value: "bbbb", hashedAt: Date()), in: bundle.dbPool)
        try insert(FileHashRecord(fileId: fileB.id, algo: "c4", value: "cccc", hashedAt: Date()), in: bundle.dbPool)
        // fileC has no fileHash rows at all.

        let result = try queries.fileHashes(fileIds: [fileA.id, fileB.id, fileC.id])
        XCTAssertEqual(result[fileA.id], ["md5": "aaaa", "sha1": "bbbb"])
        XCTAssertEqual(result[fileB.id], ["c4": "cccc"])
        XCTAssertNil(result[fileC.id])

        XCTAssertEqual(try queries.fileHashes(fileIds: []), [:])
    }

    // MARK: 2. PDF — job report, no contact sheet

    func testJobReportPDFWithoutContactSheet() throws {
        let bundle = try makeBundle()
        let fixture = try makeJobFixture(bundle: bundle)
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        let context = ReportContext(appName: "Offload", appVersion: "0.1", libraryName: bundle.name, operatorName: "Marshall")
        let pdfURL = makeTempFileURL(ext: "pdf")

        try PDFReportRenderer.renderJobReport(
            jobId: fixture.job.id, dataSource: dataSource, context: context,
            options: PDFReportRenderer.Options(includeContactSheet: false), to: pdfURL
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfURL.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: pdfURL.path)
        let byteSize = (attributes[.size] as? Int) ?? 0
        XCTAssertGreaterThan(byteSize, 1000, "a 120-row report should not be a near-empty PDF")

        guard let document = CGPDFDocument(pdfURL as CFURL) else {
            XCTFail("CGPDFDocument failed to open the rendered PDF")
            return
        }
        // 1 summary page + ceil(120 / 55) = 3 file-table pages = 4 pages.
        XCTAssertEqual(document.numberOfPages, 4)
    }

    // MARK: 3. PDF — job report, with contact sheet

    func testJobReportPDFWithContactSheet() throws {
        let bundle = try makeBundle()
        let fixture = try makeJobFixture(bundle: bundle)
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        let context = ReportContext(appName: "Offload", appVersion: "0.1", libraryName: bundle.name)
        let pdfURL = makeTempFileURL(ext: "pdf")

        let thumbsDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: thumbsDir) }

        // Drop 2 fake (undecodable) .heic files in — the renderer must fall
        // back to a placeholder rather than crash on bad image bytes.
        let clipAThumbFile = try LibraryQueries(dbPool: bundle.dbPool).middleFrameFile(clipId: fixture.clipA.id)
        let clipBThumbFile = try LibraryQueries(dbPool: bundle.dbPool).middleFrameFile(clipId: fixture.clipB.id)
        for file in [clipAThumbFile, clipBThumbFile].compactMap({ $0 }) {
            let fakeHeicURL = thumbsDir.appendingPathComponent("\(file.id).heic")
            try Data("not a real heic".utf8).write(to: fakeHeicURL)
        }

        try PDFReportRenderer.renderJobReport(
            jobId: fixture.job.id, dataSource: dataSource, context: context,
            options: PDFReportRenderer.Options(includeContactSheet: true, thumbnailsURL: thumbsDir), to: pdfURL
        )

        guard let document = CGPDFDocument(pdfURL as CFURL) else {
            XCTFail("CGPDFDocument failed to open the rendered PDF")
            return
        }
        // Contact-sheet cells: 2 clips + 20 loose video + 10 loose image = 32
        // cells, at 24/page = 2 extra pages beyond the no-contact-sheet 4.
        XCTAssertEqual(document.numberOfPages, 6)
    }

    // MARK: 4. CSV — asset scope

    func testCSVExportAssetScope() throws {
        let bundle = try makeBundle()
        let fixture = try makeJobFixture(bundle: bundle)
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        let csvURL = makeTempFileURL(ext: "csv")

        try CSVExporter.exportAssetReport(assetId: fixture.asset.id, dataSource: dataSource, to: csvURL)

        let content = try String(contentsOf: csvURL, encoding: .utf8)
        let lines = content.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        // 120 files + 1 header row.
        XCTAssertEqual(lines.count, 121)
        XCTAssertEqual(lines[0], CSVExporter.columns.joined(separator: ","))

        // The comma-containing filename must be RFC-4180 quoted.
        let commaLine = lines.first { $0.contains("loose_video_01") }
        XCTAssertNotNil(commaLine)
        XCTAssertTrue(commaLine?.hasPrefix("\"loose_video_01, take2.mov\",\"loose_video_01, take2.mov\"") ?? false)

        // A row for one of the md5-hashed files must carry that hash.
        let hashedFile = fixture.allFiles[0]
        let hashedLine = lines.first { $0.hasPrefix("\(hashedFile.relativePath),") }
        XCTAssertNotNil(hashedLine)
        XCTAssertTrue(hashedLine?.contains("md5_\(hashedFile.id.prefix(8))") ?? false)
    }

    // MARK: 5. ALE — golden file

    func testALEExportGoldenFile() throws {
        let bundle = try makeBundle()
        let queries = LibraryQueries(dbPool: bundle.dbPool)

        let asset = AssetRecord(
            id: UUID().uuidString, folderId: LibraryBundle.rootFolderID, name: "ALE Asset", kind: .cameraCard,
            originPath: "/Volumes/ALE", registeredAt: Date(), registrationMode: .offload, reelName: "A001"
        )
        try insert(asset, in: bundle.dbPool)

        let clip = ClipRecord(
            id: UUID().uuidString, assetId: asset.id, name: "Clip1", clipType: .imageSequence,
            directoryPath: "Clip1Dir", ext: "dng", frameCount: 48, totalBytes: 4800
        )
        try insert(clip, in: bundle.dbPool)

        let looseVideo = FileRecord(
            id: UUID().uuidString, assetId: asset.id, relativePath: "loose.mov", fileName: "loose.mov",
            ext: "mov", sizeBytes: 1000, mediaKind: .video, durationSec: 10.5, codec: "h264", resolution: "1920x1080",
            timecode: "01:00:00:00"
        )
        let looseAudio = FileRecord(
            id: UUID().uuidString, assetId: asset.id, relativePath: "loose.wav", fileName: "loose.wav",
            ext: "wav", sizeBytes: 500, mediaKind: .audio, durationSec: 5.0
        )
        let looseImage = FileRecord(
            id: UUID().uuidString, assetId: asset.id, relativePath: "photo.jpg", fileName: "photo.jpg",
            ext: "jpg", sizeBytes: 200, mediaKind: .image
        )
        for file in [looseVideo, looseAudio, looseImage] { try insert(file, in: bundle.dbPool) }
        XCTAssertNotNil(try queries.asset(id: asset.id)) // sanity

        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        let aleURL = makeTempFileURL(ext: "ale")
        try ALEExporter.export(assetId: asset.id, dataSource: dataSource, to: aleURL)

        let content = try String(contentsOf: aleURL, encoding: .utf8)
        let expected = """
        Heading
        FIELD_DELIM\tTABS
        VIDEO_FORMAT\t1080
        FPS\t
        AUDIO_FORMAT\t48kHz
        TAPE\tA001

        Column
        Name\tTape\tSource File\tStart\tDuration\tCodec\tResolution

        Data
        Clip1\tA001\tClip1Dir\t\t00:00:02:00\t\t
        loose.mov\tA001\tloose.mov\t01:00:00:00\t00:00:10:12\th264\t1920x1080
        loose.wav\tA001\tloose.wav\t\t00:00:05:00\t\t

        """
        XCTAssertEqual(content, expected)
    }

    // MARK: 6. No schema migration was needed for V2-M6

    func testNoNewMigrationWasNeededForReports() throws {
        let bundle = try makeBundle()
        let migrator = Migrations.makeMigrator()
        let applied = try bundle.dbPool.read { db in try migrator.appliedIdentifiers(db) }
        // Report generation (V2-M6) was entirely read-only over the schema
        // V2-M5 left behind — no migration of its own. V2-M7 (offload
        // presets) is the one that adds "v6", and wah-copyd's staging flag
        // adds "v7" and its resume checkpoints "v8" — all for unrelated reasons
        // ("v10" is the rollback-safety marker, "v11" the job `overwrite` option,
        // "v12" the job `frameExtensions` list, "v13" the task `pathInTarget`, "v14" `verifyMode` none,
        // "v15" a target per destination).
        XCTAssertEqual(applied, ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15"])
    }
}
