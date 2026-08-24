import XCTest
import GRDB
@testable import CopyEngineKit
import LibraryKit

/// End-to-end verification against real ALEXA 35 ARRIRAW footage (55k+ .arx
/// frames across 79 clip folders). These tests skip on machines that don't
/// have the footage at the expected path — they are a scale/reality check,
/// not part of the portable suite.
final class RealFootageVerificationTests: XCTestCase {
    static let dayRoot = URL(fileURLWithPath:
        "/Users/marshallhendershot/Desktop/test_footage/jeep/20250114_day001")

    private func requireFootage() throws {
        if !FileManager.default.fileExists(atPath: Self.dayRoot.path) {
            throw XCTSkip("real footage not present on this machine")
        }
    }

    func testScanClassifyAndClipDetectRealDay() throws {
        try requireFootage()

        let start = Date()
        let scanned = try FileScanner.scan(root: Self.dayRoot)
        let scanSeconds = Date().timeIntervalSince(start)

        let arx = scanned.filter { $0.ext == "arx" }
        let xml = scanned.filter { $0.ext == "xml" }
        let mov = scanned.filter { $0.ext == "mov" }
        XCTAssertEqual(arx.count, 55_762, "every .arx frame scanned")
        XCTAssertEqual(xml.count, 79, "one ARRI sidecar per clip folder")
        XCTAssertEqual(mov.count, 8, "partial proxy coverage")
        XCTAssertTrue(arx.allSatisfy { $0.mediaKind == .image })
        XCTAssertTrue(xml.allSatisfy { $0.mediaKind == .sidecar })
        XCTAssertTrue(mov.allSatisfy { $0.mediaKind == .video })

        let clips = ClipDetector.detect(files: scanned)
        XCTAssertEqual(clips.count, 79, "exactly one clip per ARRI clip folder")
        XCTAssertTrue(clips.allSatisfy { $0.clipType == .imageSequence })
        XCTAssertTrue(clips.allSatisfy { $0.frameCount >= 3 })
        XCTAssertEqual(clips.reduce(0) { $0 + $1.frameCount }, 55_762,
                       "every frame belongs to exactly one clip")

        let c001 = try XCTUnwrap(clips.first { $0.name == "C001C001_250110_R25P" })
        XCTAssertEqual(c001.frameCount, 72)
        XCTAssertEqual(c001.firstFrame, 34_225)

        print("REAL-FOOTAGE: scanned \(scanned.count) files in \(String(format: "%.1f", scanSeconds))s; \(clips.count) clips")
        XCTAssertLessThan(scanSeconds, 120, "metadata scan of 55k files stays fast")
    }

    func testCardDetectorRecognizesRealArriDay() throws {
        try requireFootage()
        let detection = CardDetector.detect(root: Self.dayRoot)
        print("REAL-FOOTAGE: vendor=\(String(describing: detection.vendor)) reel=\(String(describing: detection.reelName))")
        XCTAssertEqual(detection.vendor, .arri)
        XCTAssertTrue(detection.isCameraCard)
        XCTAssertNotNil(detection.reelName)
    }

    func testMultiHashIndexOfOneRealClip() async throws {
        try requireFootage()
        let clipFolder = Self.dayRoot.appendingPathComponent(
            "ocn/C001R25P/C001R25P/C001C001_250110_R25P")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("real-footage-verify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let bundle = try LibraryBundle.create(
            at: tempDir.appendingPathComponent("Verify.offloadlib"))
        let engine = CopyEngine(bundle: bundle)

        let start = Date()
        let jobId = try await engine.createJob(
            source: clipFolder, destinations: [], label: "real clip index",
            targetFolderId: "root", mode: .index,
            hashAlgos: HashAlgorithm.allCases)
        try await engine.start(jobId: jobId)
        _ = try await engine.awaitJob(jobId: jobId)
        let seconds = Date().timeIntervalSince(start)

        let (job, files, hashRows) = try await bundle.dbPool.read { db in
            (try CopyJobRecord.fetchOne(db, key: jobId),
             try FileRecord.fetchCount(db),
             try FileHashRecord.fetchCount(db))
        }
        XCTAssertEqual(job?.state, .completed)
        // 72 frames + 1 xml sidecar + 1 proxy mov = 74 files, 6 algos each
        XCTAssertEqual(files, 74)
        XCTAssertEqual(hashRows, 74 * HashAlgorithm.allCases.count)
        print("REAL-FOOTAGE: indexed+6-algo-hashed 504MB ARRIRAW clip in \(String(format: "%.1f", seconds))s")
    }
}
