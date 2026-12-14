import Foundation
import LibraryKit
import XCTest
@testable import CopyEngineKit

final class ClipDetectorTests: XCTestCase {
    // MARK: - Synthetic-array helpers

    private func makeScannedFile(
        relativePath: String,
        sizeBytes: Int64 = 1000,
        mediaKind: MediaKind = .image
    ) -> ScannedFile {
        let fileName = String(relativePath.split(separator: "/").last!)
        let ext = fileName.contains(".") ? String(fileName.split(separator: ".").last!) : ""
        return ScannedFile(
            relativePath: relativePath, fileName: fileName, ext: ext, sizeBytes: sizeBytes, modDate: nil,
            mediaKind: mediaKind
        )
    }

    // MARK: 1. `<base>.<digits>.<ext>` (ARRI style)

    func testImageSequenceDotDigitsPattern() {
        let frames = 885528...885539
        let files = frames.map { makeScannedFile(relativePath: "C001/C001.\($0).arx") }

        let clips = ClipDetector.detect(files: files)

        XCTAssertEqual(clips.count, 1)
        let clip = clips[0]
        XCTAssertEqual(clip.clipType, .imageSequence)
        XCTAssertEqual(clip.name, "C001")
        XCTAssertEqual(clip.directoryPath, "C001")
        XCTAssertEqual(clip.ext, "arx")
        XCTAssertEqual(clip.firstFrame, 885528)
        XCTAssertEqual(clip.lastFrame, 885539)
        XCTAssertEqual(clip.frameCount, files.count)
        XCTAssertEqual(clip.memberRelativePaths.first, "C001/C001.885528.arx")
        XCTAssertEqual(clip.memberRelativePaths.last, "C001/C001.885539.arx")
    }

    // MARK: 2. `<base>_<digits>.<ext>`

    func testImageSequenceUnderscoreDigitsPattern() {
        let files = (1...5).map { makeScannedFile(relativePath: "seq/shot_000\($0).dng") }

        let clips = ClipDetector.detect(files: files)

        XCTAssertEqual(clips.count, 1)
        XCTAssertEqual(clips[0].name, "shot")
        XCTAssertEqual(clips[0].ext, "dng")
        XCTAssertEqual(clips[0].frameCount, 5)
        XCTAssertEqual(clips[0].firstFrame, 1)
        XCTAssertEqual(clips[0].lastFrame, 5)
    }

    // MARK: 2b. Frame number after a non-`.`/`_` separator (frame formats only)

    func testRenderNamingWithBracketedRangeGroupsAsOneSequence() {
        let frames = 1183404...1183418
        let files = frames.map {
            makeScannedFile(relativePath: "C003C002_250110_R25P/C003C002_250110_R25P.[1183404-1183918]0\($0).exr")
        }

        let clips = ClipDetector.detect(files: files)

        XCTAssertEqual(clips.count, 1)
        XCTAssertEqual(clips[0].clipType, .imageSequence)
        XCTAssertEqual(clips[0].name, "C003C002_250110_R25P")
        XCTAssertEqual(clips[0].ext, "exr")
        XCTAssertEqual(clips[0].frameCount, 15)
        XCTAssertEqual(clips[0].firstFrame, 1183404)
        XCTAssertEqual(clips[0].lastFrame, 1183418)
        XCTAssertEqual(
            clips[0].memberRelativePaths.first,
            "C003C002_250110_R25P/C003C002_250110_R25P.[1183404-1183918]01183404.exr"
        )
    }

    func testDashSeparatedFramesGroupWithCleanName() {
        let files = (1...4).map { makeScannedFile(relativePath: "seq/plate-000\($0).dpx") }
        let clips = ClipDetector.detect(files: files)
        XCTAssertEqual(clips.count, 1)
        XCTAssertEqual(clips[0].name, "plate")
        XCTAssertEqual(clips[0].frameCount, 4)
    }

    func testCameraClipAndPhotoCountersAreNotSequences() {
        let files = (1...4).map { makeScannedFile(relativePath: "M4ROOT/CLIP/C000\($0).MP4", mediaKind: .video) }
            + (1...4).map { makeScannedFile(relativePath: "DCIM/100MSDCF/DSC0123\($0).JPG") }
            + (1...4).map { makeScannedFile(relativePath: "CLIPS/A001C00\($0).mov", mediaKind: .video) }
        XCTAssertTrue(ClipDetector.detect(files: files).isEmpty)
    }

    func testSeparatedPhotoAudioAndVideoCountersAreNotSequences() {
        let files = (1...3).map { makeScannedFile(relativePath: "DCIM/DSC_000\($0).JPG") }
            + (1...3).map { makeScannedFile(relativePath: "DCIM/IMG.000\($0).HEIC") }
            + (1...3).map { makeScannedFile(relativePath: "SOUND/take_00\($0).WAV", mediaKind: .audio) }
            + (1...3).map { makeScannedFile(relativePath: "CLIPS/clip_00\($0).MXF", mediaKind: .video) }
        XCTAssertTrue(ClipDetector.detect(files: files).isEmpty)
    }

    func testAppleDoubleFilesAreNotFrames() {
        let files = (1...3).map { makeScannedFile(relativePath: "seq/._shot.000\($0).exr") }
        XCTAssertTrue(ClipDetector.detect(files: files).isEmpty)
    }

    func testDifferentSeparatorsDoNotMerge() {
        let files = (1...3).map { makeScannedFile(relativePath: "seq/shot.000\($0).exr") }
            + (1...3).map { makeScannedFile(relativePath: "seq/shot]000\($0).exr") }
        XCTAssertEqual(ClipDetector.detect(files: files).count, 2)
    }

    // MARK: 3. Broken range — contiguity not required

    func testBrokenRangeSequenceContiguityNotRequired() {
        let frameNumbers = [100, 101, 105, 110] // gaps; same base/ext/3-digit-width throughout
        let files = frameNumbers.map { makeScannedFile(relativePath: "seq/frame_\($0).dpx") }

        let clips = ClipDetector.detect(files: files)

        XCTAssertEqual(clips.count, 1)
        let clip = clips[0]
        XCTAssertEqual(clip.frameCount, 4, "frameCount is the actual member count, not the range's span")
        XCTAssertEqual(clip.firstFrame, 100)
        XCTAssertEqual(clip.lastFrame, 110)
    }

    // MARK: 4. Inconsistent digit width does not merge

    func testInconsistentDigitWidthDoesNotMerge() {
        let files = [
            makeScannedFile(relativePath: "seq/frame_001.dpx"),
            makeScannedFile(relativePath: "seq/frame_002.dpx"),
            makeScannedFile(relativePath: "seq/frame_0003.dpx"), // 4-digit width, different group
            makeScannedFile(relativePath: "seq/frame_0004.dpx"),
        ]

        let clips = ClipDetector.detect(files: files)

        XCTAssertTrue(clips.isEmpty, "each digit-width group only has 2 members, below the minimum of 3")
    }

    // MARK: 5. Fewer than 3 stays loose

    func testFewerThanThreeFramesStaysLoose() {
        let files = (1...2).map { makeScannedFile(relativePath: "seq/shot_000\($0).dng") }
        XCTAssertTrue(ClipDetector.detect(files: files).isEmpty)
    }

    // MARK: 6. RED `.RDC` folder grouping

    func testRedRDCFolderGrouping() {
        let files = [
            makeScannedFile(relativePath: "A001_C001.RDC/A001_C001_001.R3D", mediaKind: .video),
            makeScannedFile(relativePath: "A001_C001.RDC/A001_C001_002.R3D", mediaKind: .video),
            makeScannedFile(relativePath: "A001_C001.RDC/A001_C001_003.R3D", mediaKind: .video),
            makeScannedFile(relativePath: "A001_C001.RDC/A001_C001.RMD", mediaKind: .sidecar), // stays loose
        ]

        let clips = ClipDetector.detect(files: files)

        XCTAssertEqual(clips.count, 1)
        let clip = clips[0]
        XCTAssertEqual(clip.clipType, .redClip)
        XCTAssertEqual(clip.name, "A001_C001")
        XCTAssertEqual(clip.directoryPath, "A001_C001.RDC")
        XCTAssertEqual(clip.ext, "r3d")
        XCTAssertEqual(clip.frameCount, 3)
        XCTAssertNil(clip.firstFrame)
        XCTAssertNil(clip.lastFrame)
        XCTAssertEqual(
            Set(clip.memberRelativePaths),
            Set([
                "A001_C001.RDC/A001_C001_001.R3D",
                "A001_C001.RDC/A001_C001_002.R3D",
                "A001_C001.RDC/A001_C001_003.R3D",
            ])
        )
    }

    // MARK: 7. Unrelated files produce no clip

    func testUnrelatedFilesProduceNoClip() {
        let files = [
            makeScannedFile(relativePath: "misc/report.pdf", mediaKind: .sidecar),
            makeScannedFile(relativePath: "misc/photo.jpg", mediaKind: .image),
            makeScannedFile(relativePath: "misc/audio.wav", mediaKind: .audio),
        ]
        XCTAssertTrue(ClipDetector.detect(files: files).isEmpty)
    }

    // MARK: - Temp-dir integration, replicating a real ARRIRAW day-folder layout

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Real ALEXA 35-style layout: 3 ARRIRAW clip folders (5-10 `.arx`
    /// frames each, 7-digit frame numbers), one broken-range clip, one
    /// `<base>_NNNN.dng` sequence, one `.RDC` folder with 3 `.R3D` parts, and
    /// one directory of unrelated files that must yield no clip at all.
    func testTempDirIntegrationReplicatingARRIDayFolder() throws {
        let root = try makeTempDir()
        let fm = FileManager.default

        let clipSpecs: [(name: String, frameStart: Int, count: Int)] = [
            ("C001C001_250110_R25P", 885_528, 7),
            ("C001C002_250110_R25P", 900_000, 5),
            ("C001C004_250110_R25P", 910_010, 10),
        ]
        for spec in clipSpecs {
            let dir = root.appendingPathComponent(spec.name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for i in 0..<spec.count {
                let frame = spec.frameStart + i
                let name = "\(spec.name).\(String(format: "%07d", frame)).arx"
                try Data([0]).write(to: dir.appendingPathComponent(name))
            }
        }

        // Broken-range clip: same base/ext/width, but a gap in the middle.
        let brokenName = "C001C003_250110_R25P"
        let brokenDir = root.appendingPathComponent(brokenName, isDirectory: true)
        try fm.createDirectory(at: brokenDir, withIntermediateDirectories: true)
        let brokenFrames = [920_000, 920_001, 920_005, 920_006]
        for frame in brokenFrames {
            let name = "\(brokenName).\(String(format: "%07d", frame)).arx"
            try Data([0]).write(to: brokenDir.appendingPathComponent(name))
        }

        // A `<base>_NNNN.dng` sequence.
        let dngDir = root.appendingPathComponent("DNG_Sequence", isDirectory: true)
        try fm.createDirectory(at: dngDir, withIntermediateDirectories: true)
        for i in 1...6 {
            try Data([0]).write(to: dngDir.appendingPathComponent("plate_\(String(format: "%04d", i)).dng"))
        }

        // A `.RDC` folder with 3 `.R3D` parts.
        let rdcDir = root.appendingPathComponent("B001_C001.RDC", isDirectory: true)
        try fm.createDirectory(at: rdcDir, withIntermediateDirectories: true)
        for i in 1...3 {
            try Data([0]).write(to: rdcDir.appendingPathComponent("B001_C001_\(String(format: "%03d", i)).R3D"))
        }

        // A directory of unrelated files -> no clip.
        let miscDir = root.appendingPathComponent("Misc", isDirectory: true)
        try fm.createDirectory(at: miscDir, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: miscDir.appendingPathComponent("report.txt"))
        try Data([0]).write(to: miscDir.appendingPathComponent("photo.jpg"))
        try Data([0]).write(to: miscDir.appendingPathComponent("audio.wav"))

        let scanned = try FileScanner.scan(root: root)
        let clips = ClipDetector.detect(files: scanned)

        // One clip per ARRIRAW folder (3 regular + 1 broken-range) + the DNG
        // sequence + the RED clip = 6; Misc contributes none.
        XCTAssertEqual(clips.count, 6)

        let imageSequenceClips = clips.filter { $0.clipType == .imageSequence }
        let redClips = clips.filter { $0.clipType == .redClip }
        XCTAssertEqual(imageSequenceClips.count, 5)
        XCTAssertEqual(redClips.count, 1)

        for spec in clipSpecs {
            guard let clip = imageSequenceClips.first(where: { $0.name == spec.name }) else {
                return XCTFail("missing clip for \(spec.name)")
            }
            XCTAssertEqual(clip.ext, "arx")
            XCTAssertEqual(clip.frameCount, spec.count)
            XCTAssertEqual(clip.firstFrame, spec.frameStart)
            XCTAssertEqual(clip.lastFrame, spec.frameStart + spec.count - 1)
            XCTAssertEqual(clip.directoryPath, spec.name)
        }

        guard let broken = imageSequenceClips.first(where: { $0.name == brokenName }) else {
            return XCTFail("missing broken-range clip")
        }
        XCTAssertEqual(broken.frameCount, brokenFrames.count)
        XCTAssertEqual(broken.firstFrame, brokenFrames.min())
        XCTAssertEqual(broken.lastFrame, brokenFrames.max())

        guard let dngClip = imageSequenceClips.first(where: { $0.name == "plate" }) else {
            return XCTFail("missing DNG sequence clip")
        }
        XCTAssertEqual(dngClip.ext, "dng")
        XCTAssertEqual(dngClip.frameCount, 6)

        guard let redClip = redClips.first else { return XCTFail("missing RED clip") }
        XCTAssertEqual(redClip.name, "B001_C001")
        XCTAssertEqual(redClip.frameCount, 3)

        // Misc's files remain entirely unclaimed by any clip.
        let claimedPaths = Set(clips.flatMap(\.memberRelativePaths))
        let miscPaths = scanned.map(\.relativePath).filter { $0.hasPrefix("Misc/") }
        XCTAssertEqual(miscPaths.count, 3)
        XCTAssertTrue(miscPaths.allSatisfy { !claimedPaths.contains($0) })
    }
}
