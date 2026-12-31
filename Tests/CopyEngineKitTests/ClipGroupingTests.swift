import CopyEngineKit
import XCTest

/// The same cases as the wildatheart server's grouping tests.
final class ClipGroupingTests: XCTestCase {
    /// `name: [path or role:path]`; essence is left out.
    private func clips(_ paths: [String]) -> [String: [String]] {
        let groups = ClipGrouping.group(paths).groups
        return Dictionary(uniqueKeysWithValues: groups.map { group in
            (group.name, group.members.map { $0.role == .essence ? $0.path : "\($0.role):\($0.path)" })
        })
    }

    private func rules(_ paths: [String]) -> [String: GroupRule] {
        Dictionary(uniqueKeysWithValues: ClipGrouping.group(paths).groups.map { ($0.name, $0.rule) })
    }

    private func frames(_ before: String, _ numbers: ClosedRange<Int>, _ after: String, width: Int = 4) -> [String] {
        numbers.map { before + String(format: "%0\(width)d", $0) + after }
    }

    // MARK: - Cameras

    func testREDClipIsItsFolder() {
        let folder = "A001_C001_0101XX.RDC/A001_C001_0101XX"
        let paths = ["\(folder)_001.R3D", "\(folder)_002.R3D", "\(folder).RMD", ".DS_Store", "._A001_C001_0101XX.RDC"]
        XCTAssertEqual(clips(paths), [
            "A001_C001_0101XX": ["sidecar:\(folder).RMD", "\(folder)_001.R3D", "\(folder)_002.R3D"],
        ])
        XCTAssertEqual(ClipGrouping.group(paths).clutter, [".DS_Store", "._A001_C001_0101XX.RDC"])
    }

    func testREDCardIndexBelongsToTheCard() {
        let paths = ["A001.RDM/C001.RDC/C001_001.R3D", "A001.RDM/digital_magazine.bdm"]
        XCTAssertEqual(Array(clips(paths).keys), ["C001"])
        XCTAssertEqual(ClipGrouping.group(paths).cardFiles, ["A001.RDM/digital_magazine.bdm"])
    }

    func testSonyClipsSidecarsAndCardFiles() {
        let card = "PRIVATE/M4ROOT"
        let paths = [
            "\(card)/CLIP/C0001.MP4", "\(card)/CLIP/C0001M01.XML", "\(card)/THMBNL/C0001T01.JPG", "\(card)/MEDIAPRO.XML",
        ]
        XCTAssertEqual(clips(paths), ["C0001": ["\(card)/CLIP/C0001.MP4", "sidecar:\(card)/CLIP/C0001M01.XML"]])
        XCTAssertEqual(ClipGrouping.group(paths).cardFiles, ["\(card)/MEDIAPRO.XML", "\(card)/THMBNL/C0001T01.JPG"])
    }

    func testBRAWCanonAndXOCN() {
        XCTAssertEqual(clips(["A001.braw", "A001.sidecar"]), ["A001": ["A001.braw", "sidecar:A001.sidecar"]])
        XCTAssertEqual(rules(["CONTENTS/CLIPS001/AA0001.MXF"]), ["AA0001": .canon])
        XCTAssertEqual(rules(["DCIM/100CANON/A001C001.CRM"]), ["A001C001": .canon])
        XCTAssertEqual(
            clips(["XDROOT/Clip/A001C001.mxf", "XDROOT/Clip/A001C001M01.xml"]),
            ["A001C001": ["XDROOT/Clip/A001C001.mxf", "sidecar:XDROOT/Clip/A001C001M01.xml"]]
        )
    }

    func testARRIClipIsItsFramesWithTheirXML() {
        let name = "C004R25P/C004C008/C004C008"
        let arx = frames("\(name).", 1_360_857...1_360_860, ".arx", width: 7)
        XCTAssertEqual(clips(arx.reversed() + ["\(name).xml"]), ["C004C008": arx + ["sidecar:\(name).xml"]])
    }

    func testTwoARRIClipsInOneFolderKeepTheirOwnSidecars() {
        let a = frames("CARD/A_0001.", 1...3, ".ari"), b = frames("CARD/B_0002.", 1...3, ".ari")
        XCTAssertEqual(clips(a + b + ["CARD/A_0001.xml", "CARD/B_0002.xml", "CARD/notes.txt"]), [
            "A_0001": a + ["sidecar:CARD/A_0001.xml"],
            "B_0002": b + ["sidecar:CARD/B_0002.xml"],
            "notes.txt": ["other:CARD/notes.txt"],
        ])
    }

    func testAMixedSourceUsesEveryRule() {
        XCTAssertEqual(rules([
            "A/A001_0001.braw", "B/B001_C001.RDC/B001_C001_001.R3D", "Edit/Show.fcpbundle/a.plist",
            "Edit/Show.fcpbundle/b.mov", "Stills/IMG_1.jpg", "Stills/IMG_1.mov",
        ]), [
            "A001_0001": .braw, "B001_C001": .red, "Show.fcpbundle": .package,
            "Stills/IMG_1.jpg": .generic, "Stills/IMG_1.mov": .generic,
        ])
    }

    /// Never a card file: those can be left behind.
    func testFootageOutOfPlaceOnACardIsStillAClip() {
        let paths = ["A001.RDM/C002_001.R3D", "B/PRIVATE/M4ROOT/CLIP/C0001.ari"]
        XCTAssertEqual(Set(clips(paths).keys), ["C002_001", "C0001"])
        XCTAssertEqual(ClipGrouping.group(paths).cardFiles, [])
    }

    // MARK: - Everything else

    func testSameNamesGetTheirFolder() {
        XCTAssertEqual(Set(clips(["A/take1.mov", "B/take1.mov"]).keys), ["A/take1", "B/take1"])
    }

    func testFrameNames() {
        let paths = frames("EXR/dots.", 1...3, ".exr") + frames("DPX/under_", 1...3, ".dpx")
            + frames("R/C003.[1183404-1183918]", 1_183_405...1_183_407, ".exr", width: 8)
            + frames("T/grab-", 19262...19264, ".tiff")
        XCTAssertEqual(rules(paths), ["dots": .sequence, "under": .sequence, "C003": .sequence, "grab": .sequence])
    }

    func testFewerThanThreeFramesOrAnotherWidthStaySingle() {
        let grabs = frames("S/grab-", 7001...7003, ".tif")
        XCTAssertEqual(clips(grabs + ["S/grab-19262.tif", "S/shot.0001.exr", "S/shot.0002.exr"]), [
            "grab": grabs, "grab-19262": ["still:S/grab-19262.tif"],
            "shot.0001": ["still:S/shot.0001.exr"], "shot.0002": ["still:S/shot.0002.exr"],
        ])
    }

    func testVideoSoundAndPhotoNumbersAreNotFrames() {
        let paths = frames("PRIVATE/M4ROOT/CLIP/C", 1...3, ".MP4") + frames("DCIM/IMG_", 1...3, ".JPG")
            + frames("SOUND/T", 1...3, ".WAV")
        XCTAssertEqual(ClipGrouping.group(paths).groups.count, 9)
    }

    func testABigCardIsFast() {
        let paths = frames("C004/C004C008.", 1_000_000...1_099_999, ".arx", width: 7) + ["C004/C004C008.xml"]
        let started = Date()
        XCTAssertEqual(ClipGrouping.group(paths).groups.map(\.members.count), [100_001])
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}
