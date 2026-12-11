import XCTest
@testable import CopyEngineKit

final class FormatSnifferTests: XCTestCase {
    private func bytes(_ parts: [Any], pad: Int = 64) -> [UInt8] {
        var out: [UInt8] = []
        for part in parts {
            if let s = part as? String {
                out += Array(s.utf8)
            } else if let b = part as? [UInt8] {
                out += b
            } else if let ints = part as? [Int] {
                out += ints.map { UInt8($0) }  // array literals inside [Any] are [Int]
            } else {
                XCTFail("unsupported part \(part)")
            }
        }
        return out + [UInt8](repeating: 0, count: pad)
    }

    func testContainersAndRawFormats() {
        let size: [UInt8] = [0, 0, 0, 0x20]
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([size, "RED2"]), ext: "R3D"), .r3d)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([size, "RED1"]), ext: "r3d"), .r3d)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([size, "ftyp", "qt  "]), ext: "mov"), .quicktime)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([size, "ftyp", "qt  "]), ext: "braw"), .braw)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([size, "ftyp", "XAVC"]), ext: "MP4"), .mp4)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([size, "ftyp", "crx "]), ext: "CRM"), .crm)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([size, "wide"]), ext: "mov"), .quicktime)
        // A .mov extension on a file that is really a WAV must not fool it.
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["RIFF", [1, 0, 0, 0], "WAVE"]), ext: "mov"), .wav)
    }

    func testMXFAtStartAndAfterRunIn() {
        let key: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02, 0x04, 0x00]
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([key]), ext: "MXF"), .mxf)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([[UInt8](repeating: 0xAA, count: 300), key]), ext: "mxf"), .mxf)
    }

    func testAudioAndStills() {
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["RF64", [0, 0, 0, 0], "WAVE"]), ext: "wav"), .wav)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["FORM", [0, 0, 0, 0], "AIFF"]), ext: "aif"), .aiff)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["fLaC"]), ext: "flac"), .flac)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([[0xFF, 0xD8, 0xFF, 0xE0]]), ext: "jpg"), .jpeg)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([[0x89, 0x50, 0x4E, 0x47]]), ext: "png"), .png)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([[0x49, 0x49, 0x2A, 0x00]]), ext: "DNG"), .dng)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([[0x4D, 0x4D, 0x00, 0x2A]]), ext: "tif"), .tiff)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes([[0x76, 0x2F, 0x31, 0x01]]), ext: "exr"), .exr)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["SDPX"]), ext: "dpx"), .dpx)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["ARRI", [0x78, 0x56, 0x34, 0x12]]), ext: "ari"), .arriraw)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["CDXA", [0x12, 0x34, 0x56, 0x78]]), ext: "arx"), .arriraw)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["CDXA"]), ext: "arx"), .unknown)
        XCTAssertEqual(FormatSniffer.sniff(header: bytes(["hello"]), ext: "txt"), .unknown)
        XCTAssertEqual(FormatSniffer.sniff(header: [], ext: "mov"), .unknown)
    }
}
