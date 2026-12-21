import Foundation
import LibraryKit
import XCTest
@testable import CopyEngineKit

/// Names and the sequences they must form, shared with the wildatheart
/// server's `clip_grouping/sequences.py` (mirror these cases in its
/// `tests/test_clip_sequences.py`). The metadata records wah-copyd uploads
/// carry a sequence's first frame and `sequence`, so both sides must group
/// the same files. Every file not in an expected sequence stays its own clip
/// on the server and loose (`clipId == nil`) here.
enum SequenceGroupingFixtures {
    struct Case {
        let label: String
        let paths: [String]
        /// Clip name → member paths in frame order.
        let sequences: [String: [String]]
    }

    static func frames(_ prefix: String, _ numbers: [Int], width: Int, _ suffix: String) -> [String] {
        numbers.map { prefix + String(format: "%0\(width)d", $0) + suffix }
    }

    static let cases: [Case] = [
        Case(
            label: "camera photo counters stay separate",
            paths: frames("DCIM/100NIKON/DSC_", [1, 2, 3], width: 4, ".JPG")
                + frames("DCIM/100MSDCF/DSC", [1234, 1235, 1236], width: 5, ".JPG")
                + frames("DCIM/100CANON/IMG_", [1, 2, 3], width: 4, ".CR3")
                + frames("DCIM/100APPLE/IMG_", [1, 2, 3], width: 4, ".HEIC")
                + frames("DCIM/ARW/DSC", [1, 2, 3], width: 5, ".ARW")
                + frames("DCIM/NEF/DSC_", [1, 2, 3], width: 4, ".NEF"),
            sequences: [:]
        ),
        Case(
            label: "audio takes stay separate",
            paths: frames("SOUND/take_", [1, 2, 3], width: 3, ".WAV")
                + frames("SOUND/T", [1, 2, 3], width: 3, ".WAV")
                + frames("SOUND/scene.", [1, 2, 3], width: 2, ".wav"),
            sequences: [:]
        ),
        Case(
            label: "video clip counters stay separate",
            paths: frames("PRIVATE/M4ROOT/CLIP/C", [1, 2, 3], width: 4, ".MP4")
                + frames("CLIPS/A001_", [1, 2, 3], width: 3, ".mov")
                + frames("MXF/clip.", [1, 2, 3], width: 4, ".MXF"),
            sequences: [:]
        ),
        Case(
            label: "EXR dot and DPX underscore sequences",
            paths: frames("EXR/dots.", [1, 2, 3], width: 4, ".exr")
                + frames("DPX/under_", [1, 2, 3], width: 4, ".dpx"),
            sequences: [
                "dots": frames("EXR/dots.", [1, 2, 3], width: 4, ".exr"),
                "under": frames("DPX/under_", [1, 2, 3], width: 4, ".dpx"),
            ]
        ),
        Case(
            label: "ARRIRAW .arx sequence",
            paths: frames("C004R25P/C004C008_250110_R25P/C004C008_250110_R25P.", [1360857, 1360858, 1360859],
                          width: 7, ".arx"),
            sequences: [
                "C004C008_250110_R25P": frames(
                    "C004R25P/C004C008_250110_R25P/C004C008_250110_R25P.", [1360857, 1360858, 1360859],
                    width: 7, ".arx"
                ),
            ]
        ),
        Case(
            label: "bracketed render range and dash-separated TIFF",
            paths: frames("R/C003C002_250110_R25P.[1183404-1183918]", [1183405, 1183406, 1183407], width: 8, ".exr")
                + frames("T/grab-", [19262, 19263, 19264], width: 5, ".tiff"),
            sequences: [
                "C003C002_250110_R25P": frames(
                    "R/C003C002_250110_R25P.[1183404-1183918]", [1183405, 1183406, 1183407], width: 8, ".exr"
                ),
                "grab": frames("T/grab-", [19262, 19263, 19264], width: 5, ".tiff"),
            ]
        ),
        Case(
            label: "frame-number width splits a sequence",
            paths: frames("S/grab-", [7001, 7002, 7003, 19262], width: 4, ".tif")
                + frames("S/plate_", [1, 2], width: 3, ".dpx") + frames("S/plate_", [3, 4], width: 4, ".dpx"),
            sequences: ["grab": frames("S/grab-", [7001, 7002, 7003], width: 4, ".tif")]
        ),
        Case(
            label: "fewer than three frames stay single",
            paths: frames("S/shot.", [1, 2], width: 4, ".exr") + ["S/single.exr"],
            sequences: [:]
        ),
        Case(
            label: "separator and folder are part of the key",
            paths: frames("S/shot.", [1, 2, 3], width: 4, ".exr") + frames("S/shot]", [1, 2, 3], width: 4, ".exr"),
            sequences: [
                "shot": frames("S/shot.", [1, 2, 3], width: 4, ".exr"),
                "shot]": frames("S/shot]", [1, 2, 3], width: 4, ".exr"),
            ]
        ),
        Case(
            label: "mixed folder: frames group, photos, audio and video stay single",
            paths: frames("MIX/plate.", [1, 2, 3, 4], width: 4, ".dpx")
                + frames("MIX/ref_", [1, 2, 3], width: 4, ".jpg")
                + frames("MIX/take_", [1, 2, 3], width: 3, ".wav")
                + frames("MIX/clip_", [1, 2, 3], width: 3, ".mov"),
            sequences: ["plate": frames("MIX/plate.", [1, 2, 3, 4], width: 4, ".dpx")]
        ),
        Case(
            label: "frames in frame order, not name order",
            paths: ["S/shot.12.exr", "S/shot.10.exr", "S/shot.11.exr"],
            sequences: ["shot": ["S/shot.10.exr", "S/shot.11.exr", "S/shot.12.exr"]]
        ),
    ]
}

final class SequenceGroupingFixtureTests: XCTestCase {
    private func scanned(_ relativePath: String) -> ScannedFile {
        let fileName = String(relativePath.split(separator: "/").last!)
        let ext = (fileName as NSString).pathExtension
        return ScannedFile(
            relativePath: relativePath, fileName: fileName, ext: ext, sizeBytes: 1, modDate: nil,
            mediaKind: MediaClassifier.mediaKind(forExtension: ext) ?? .image
        )
    }

    func testSharedFixturesGroupLikeTheServer() {
        for fixture in SequenceGroupingFixtures.cases {
            let clips = ClipDetector.detect(files: fixture.paths.map(scanned))
            XCTAssertTrue(clips.allSatisfy { $0.clipType == .imageSequence }, fixture.label)
            let found = Dictionary(clips.map { ($0.name, $0.memberRelativePaths) }, uniquingKeysWith: { a, _ in a })
            XCTAssertEqual(clips.count, fixture.sequences.count, fixture.label)
            XCTAssertEqual(found, fixture.sequences, fixture.label)
        }
    }
    /// The frame list is the server's editable `frame` list, passed per job:
    /// an extension the admin added (`jpg`) groups only when it's passed in,
    /// and one left off the list (`dpx`) stops grouping.
    func testCustomFrameListDecidesWhatGroups() {
        let jpgs = SequenceGroupingFixtures.frames("SCANS/plate.", [1, 2, 3], width: 4, ".JPG")
        let dpxs = SequenceGroupingFixtures.frames("SCANS/grade.", [1, 2, 3], width: 4, ".dpx")
        let files = (jpgs + dpxs).map(scanned)

        XCTAssertEqual(ClipDetector.detect(files: files).map(\.name), ["grade"], "default list: dpx only")
        let custom = ClipDetector.normalizedExtensions([".JPG", " "])
        XCTAssertEqual(custom, ["jpg"])
        let clips = ClipDetector.detect(files: files, frameExtensions: custom)
        XCTAssertEqual(clips.map(\.name), ["plate"])
        XCTAssertEqual(clips.first?.memberRelativePaths, jpgs)
        XCTAssertTrue(ClipDetector.detect(files: files, frameExtensions: []).isEmpty, "an empty list groups nothing")
    }
}
