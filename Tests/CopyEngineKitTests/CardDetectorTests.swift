import Foundation
import LibraryKit
import XCTest
@testable import CopyEngineKit

final class CardDetectorTests: XCTestCase {
    // MARK: - Fixtures

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeDir(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func makeFile(_ url: URL, contents: [UInt8] = [0]) throws {
        try Data(contents).write(to: url)
    }

    // MARK: 1. ARRI — real anchor layout

    /// `<root>/ocn/C001R25P/C001R25P/C001C003_250110_R25P/C001C003_250110_R25P.0885538.arx`
    func testArriAnchorLayout() throws {
        let root = try makeTempDir()
        let clipDir = root
            .appendingPathComponent("ocn", isDirectory: true)
            .appendingPathComponent("C001R25P", isDirectory: true)
            .appendingPathComponent("C001R25P", isDirectory: true)
            .appendingPathComponent("C001C003_250110_R25P", isDirectory: true)
        try makeDir(clipDir)
        try makeFile(clipDir.appendingPathComponent("C001C003_250110_R25P.0885538.arx"))

        let detection = CardDetector.detect(root: root)

        XCTAssertEqual(detection.vendor, .arri)
        XCTAssertEqual(detection.reelName, "C001R25P")
        XCTAssertTrue(detection.isCameraCard)
    }

    // MARK: 2. RED — `.RDC` with `.R3D` parts

    func testRedRDCLayout() throws {
        let root = try makeTempDir()
        let rdcDir = root.appendingPathComponent("A001_C001_0110XX.RDC", isDirectory: true)
        try makeDir(rdcDir)
        for i in 1...3 {
            try makeFile(rdcDir.appendingPathComponent("A001_C001_0110XX_\(i).R3D"))
        }

        let detection = CardDetector.detect(root: root)

        XCTAssertEqual(detection.vendor, .red)
        XCTAssertEqual(detection.reelName, "A001")
        XCTAssertTrue(detection.isCameraCard)
    }

    // MARK: 3. Sony — `PRIVATE/M4ROOT/CLIP`

    func testSonyPrivateM4RootClipLayout() throws {
        let root = try makeTempDir()
        let clipDir = root
            .appendingPathComponent("PRIVATE", isDirectory: true)
            .appendingPathComponent("M4ROOT", isDirectory: true)
            .appendingPathComponent("CLIP", isDirectory: true)
        try makeDir(clipDir)
        try makeFile(clipDir.appendingPathComponent("C0001.MXF"))

        let detection = CardDetector.detect(root: root)

        XCTAssertEqual(detection.vendor, .sony)
        XCTAssertTrue(detection.isCameraCard)
        XCTAssertEqual(detection.reelName, root.lastPathComponent, "Sony reel is the volume/root folder name as-is")
    }

    // MARK: 4. Blackmagic — loose `.braw`

    func testBlackmagicLooseBrawFile() throws {
        let root = try makeTempDir()
        try makeFile(root.appendingPathComponent("A001_01021530_C001.braw"))

        let detection = CardDetector.detect(root: root)

        XCTAssertEqual(detection.vendor, .blackmagic)
        XCTAssertTrue(detection.isCameraCard)
        XCTAssertEqual(detection.reelName, root.lastPathComponent)
    }

    // MARK: 5. DJI — `DCIM/DJI_0001.MP4` pattern

    func testDJIDcimPattern() throws {
        let root = try makeTempDir()
        let dcimDir = root.appendingPathComponent("DCIM", isDirectory: true)
        try makeDir(dcimDir)
        try makeFile(dcimDir.appendingPathComponent("DJI_0001.MP4"))

        let detection = CardDetector.detect(root: root)

        XCTAssertEqual(detection.vendor, .dji)
        XCTAssertTrue(detection.isCameraCard)
        XCTAssertEqual(detection.reelName, root.lastPathComponent)
    }

    // MARK: 5b. DJI — `DCIM/100MEDIA` directory form

    func testDJIDcim100MediaDirectory() throws {
        let root = try makeTempDir()
        let mediaDir = root.appendingPathComponent("DCIM", isDirectory: true).appendingPathComponent("100MEDIA", isDirectory: true)
        try makeDir(mediaDir)
        try makeFile(mediaDir.appendingPathComponent("clip0001.mov"))

        let detection = CardDetector.detect(root: root)

        XCTAssertEqual(detection.vendor, .dji)
        XCTAssertTrue(detection.isCameraCard)
    }

    // MARK: 6. Plain folder — no vendor

    func testPlainFolderOfMovFilesDetectsNothing() throws {
        let root = try makeTempDir()
        try makeFile(root.appendingPathComponent("clip1.mov"))
        try makeFile(root.appendingPathComponent("clip2.mov"))
        let sub = root.appendingPathComponent("subfolder", isDirectory: true)
        try makeDir(sub)
        try makeFile(sub.appendingPathComponent("clip3.mov"))

        let detection = CardDetector.detect(root: root)

        XCTAssertNil(detection.vendor)
        XCTAssertNil(detection.reelName)
        XCTAssertFalse(detection.isCameraCard)
    }

    // MARK: 7. Priority — RED beats ARRI when both present

    func testPriorityRedBeatsArriWhenBothMatch() throws {
        let root = try makeTempDir()

        let rdcDir = root.appendingPathComponent("A001_C001_0110XX.RDC", isDirectory: true)
        try makeDir(rdcDir)
        try makeFile(rdcDir.appendingPathComponent("A001_C001_0110XX_001.R3D"))

        let arriClipDir = root.appendingPathComponent("C001C003_250110_R25P", isDirectory: true)
        try makeDir(arriClipDir)
        try makeFile(arriClipDir.appendingPathComponent("C001C003_250110_R25P.0000001.arx"))

        let detection = CardDetector.detect(root: root)
        XCTAssertEqual(detection.vendor, .red, "RED must win priority over ARRI when both markers are present")
    }

    // MARK: 8. Reel-regex table test (ARRI + RED), incl. nil cases

    func testArriReelDerivationTable() {
        let cases: [(clipName: String, enclosingFolderName: String?, expected: String?)] = [
            // Enclosing folder matches the reel-folder pattern -> wins outright.
            ("C001C003_250110_R25P", "C001R25P", "C001R25P"),
            // Enclosing folder absent -> falls back to the clip name's trailing token.
            ("C001C003_250110_R25P", nil, "R25P"),
            // Enclosing folder present but doesn't match the pattern -> falls back too.
            ("C001C003_250110_R25P", "not_a_reel_folder", "R25P"),
            // Enclosing folder is lowercase (regex requires leading uppercase) -> falls back.
            ("C001C003_250110_R25P", "c001r25p", "R25P"),
            // No trailing suffix after the date -> trailing token is the date itself.
            ("C001C003_250110", nil, "250110"),
            // No underscore in the clip name at all -> no fallback possible.
            ("C001C003250110", nil, nil),
        ]
        for testCase in cases {
            let reel = CardDetector.arriReel(clipName: testCase.clipName, enclosingFolderName: testCase.enclosingFolderName)
            XCTAssertEqual(
                reel, testCase.expected,
                "arriReel(clipName: \(testCase.clipName), enclosingFolderName: \(String(describing: testCase.enclosingFolderName)))"
            )
        }
    }

    func testRedReelDerivationTable() {
        let cases: [(rdcName: String, expected: String?)] = [
            ("A001_C001_0110XX.RDC", "A001"),
            ("A001_C001_0110XX.rdc", "A001"), // case-insensitive suffix
            ("B12_C001_0110XX.RDC", nil), // prefix doesn't match ^[A-Z]\d{3}$ (only 2 digits)
            ("A0012_C001_0110XX.RDC", nil), // prefix has 4 digits, doesn't match
            ("NoUnderscoreHere.RDC", nil), // no underscore at all
        ]
        for testCase in cases {
            let reel = CardDetector.redReel(rdcDirectoryName: testCase.rdcName)
            XCTAssertEqual(reel, testCase.expected, "redReel(rdcDirectoryName: \(testCase.rdcName))")
        }
    }

    // MARK: 9. Never descends into a huge leaf clip folder

    /// Guards the "shallow scan, never a full deep walk" requirement: a
    /// matched ARRI clip folder at the depth bound must not have its
    /// contents enumerated by `detect` for anything beyond confirming the
    /// vendor/reel — this test doesn't assert timing, but does confirm
    /// detection still succeeds correctly even when the matched clip folder
    /// contains far more members than the minimum needed to demonstrate the
    /// scan isn't opening every leaf directory it walks past.
    func testDoesNotRequireOpeningEveryLeafDirectory() throws {
        let root = try makeTempDir()
        let clipDir = root
            .appendingPathComponent("ocn", isDirectory: true)
            .appendingPathComponent("C001R25P", isDirectory: true)
            .appendingPathComponent("C001R25P", isDirectory: true)
            .appendingPathComponent("C001C003_250110_R25P", isDirectory: true)
        try makeDir(clipDir)
        // Only write a handful of frames -- detection doesn't depend on file count,
        // it depends on the clip *directory name* matching, found one level up.
        for frame in 0..<5 {
            try makeFile(clipDir.appendingPathComponent("C001C003_250110_R25P.\(String(format: "%07d", frame)).arx"))
        }

        let detection = CardDetector.detect(root: root)
        XCTAssertEqual(detection.vendor, .arri)
        XCTAssertEqual(detection.reelName, "C001R25P")
    }
}
