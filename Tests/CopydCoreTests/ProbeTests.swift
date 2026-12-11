import CopyEngineKit
@testable import CopydCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class ProbeTests: XCTestCase {
    /// The LGPL build from scripts/ffprobe, if it has been built in this checkout.
    private var builtFFprobe: FFprobe? {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = repo.appendingPathComponent(".build/ffprobe/ffprobe")
        return FileManager.default.isExecutableFile(atPath: url.path) ? FFprobe(executable: url) : nil
    }

    // MARK: - ffprobe JSON

    func testParsesProResFixture() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ffprobe-prores-mov", withExtension: "json", subdirectory: "Fixtures"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? JSONObject)
        let fields = FFprobe.parse(object)
        XCTAssertEqual(fields.container, "mov")
        XCTAssertEqual(fields.codec, "prores")
        XCTAssertEqual(fields.codecTag, "apcn")
        XCTAssertEqual(fields.profile, "Standard")
        XCTAssertEqual(fields.width, 1920)
        XCTAssertEqual(fields.height, 1080)
        XCTAssertEqual(fields.fps, "24000/1001")
        XCTAssertEqual(fields.startTimecode, "13:38:30:10")
        XCTAssertEqual(fields.audioChannels, 2)
        XCTAssertEqual(fields.audioCodec, "pcm_s24le")
        XCTAssertNotNil(fields.durationFrames)
        XCTAssertEqual(Double(fields.durationFrames ?? 0) / (24000.0 / 1001.0), fields.durationSeconds ?? 0, accuracy: 0.1)
    }

    // MARK: - Header metadata

    func testRedReelFromClipName() {
        XCTAssertEqual(HeaderMetadata.redReel(fromClipName: "A001_C002_0101XX"), "A001")
        XCTAssertEqual(HeaderMetadata.redReel(fromClipName: "B014_C011_1231AB_001"), "B014")
        XCTAssertNil(HeaderMetadata.redReel(fromClipName: "clip.mov"))
    }

    func testRationalFrameRates() {
        XCTAssertEqual(HeaderMetadata.rationalFPS("23.976"), "24000/1001")
        XCTAssertEqual(HeaderMetadata.rationalFPS("29.97"), "30000/1001")
        XCTAssertEqual(HeaderMetadata.rationalFPS("25"), "25/1")
        XCTAssertEqual(HeaderMetadata.rationalFPS("24000/1001"), "24000/1001")
        XCTAssertEqual(HeaderMetadata.rationalFPS("12.5"), "12500/1000")
        XCTAssertNil(HeaderMetadata.rationalFPS("fast"))
    }

    func testRMDAndBRAWSidecars() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rmd = dir.appendingPathComponent("A001_C002_0101XX.RMD")
        try Data(Self.rmdXML.utf8).write(to: rmd)
        let red = try XCTUnwrap(HeaderMetadata.rmd(at: rmd))
        XCTAssertEqual(red.fields.cameraModel, "V-RAPTOR")
        XCTAssertEqual(red.fields.cameraSerial, "123456")
        XCTAssertEqual(red.fields.fps, "24000/1001")
        XCTAssertEqual(red.fields.width, 8192)
        XCTAssertEqual(red.fields.startTimecode, "01:00:00:00")

        let sidecar = dir.appendingPathComponent("A001_0101.sidecar")
        try Data(#"{"camera_type": "Blackmagic URSA Cine 12K", "camera_serial": "BM-77", "fps": "25", "nested": {"reel": "007"}}"#.utf8).write(to: sidecar)
        let braw = try XCTUnwrap(HeaderMetadata.brawSidecar(at: sidecar))
        XCTAssertEqual(braw.fields.cameraModel, "Blackmagic URSA Cine 12K")
        XCTAssertEqual(braw.fields.cameraSerial, "BM-77")
        XCTAssertEqual(braw.fields.fps, "25/1")
        XCTAssertEqual(braw.fields.reelName, "007")
        XCTAssertEqual(braw.values["nested.reel"], "007")
    }

    // MARK: - End to end through wah-copyd

    func testOffloadProducesMetadataFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("card", isDirectory: true)
        try Self.makeCard(at: card)

        let ffprobe = builtFFprobe
        let collector = LineCollector()
        let server = try CopydServer.open(
            home: CopydHome(root: root.appendingPathComponent("home")), out: collector.writer, ffprobe: ffprobe
        )
        try await server.startup(watchVolumes: false)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": card.path, "destinations": [root.appendingPathComponent("nas/A001").path], "label": "A001",
        ])
        XCTAssertTrue(started.ok, "\(started)")
        let ready = try await collector.waitFor { $0["event"] as? String == "metadataReady" }

        let lines = try String(contentsOfFile: try XCTUnwrap(ready["metadataPath"] as? String), encoding: .utf8)
            .split(separator: "\n").map { try JSONLine.decode(String($0)) }
        XCTAssertEqual(lines.first?["schema"] as? String, "wah-metadata/1")
        let records = Dictionary(uniqueKeysWithValues: lines.compactMap { line -> (String, JSONObject)? in
            (line["path"] as? String).map { ($0, line) }
        })
        XCTAssertEqual(records.count, 3, "one RED clip (not one per segment), one WAV, one PNG: \(records.keys)")

        // RED: probed once for the clip, segments counted, header fields filled.
        let red = try XCTUnwrap(records["A001_C002_0101XX.RDC/A001_C002_0101XX_001.R3D"])
        XCTAssertEqual(red["format"] as? String, "r3d")
        XCTAssertEqual(red["segments"] as? Int, 3)
        XCTAssertEqual(red["status"] as? String, "partial")
        XCTAssertEqual(red["source"] as? String, "header")
        let redFields = try XCTUnwrap(red["fields"] as? JSONObject)
        XCTAssertEqual(redFields["reelName"] as? String, "A001")
        XCTAssertEqual(redFields["fps"] as? String, "24000/1001")

        // Still: dimensions from the image header, no ffprobe.
        let png = try XCTUnwrap(records["DCIM/IMG_0001.PNG"])
        XCTAssertEqual(png["status"] as? String, "extracted")
        XCTAssertEqual(png["source"] as? String, "image_header")
        XCTAssertEqual((png["fields"] as? JSONObject)?["width"] as? Int, 8)

        // WAV: measured by ffprobe when it's built.
        let wav = try XCTUnwrap(records["SOUND/SOUND_001.WAV"])
        XCTAssertEqual(wav["format"] as? String, "wav")
        if ffprobe != nil {
            XCTAssertEqual(wav["status"] as? String, "extracted")
            let fields = try XCTUnwrap(wav["fields"] as? JSONObject)
            XCTAssertEqual(fields["audioChannels"] as? Int, 2)
            XCTAssertEqual(fields["audioSampleRate"] as? Int, 48_000)
            XCTAssertEqual(fields["audioCodec"] as? String, "pcm_s16le")
        } else {
            XCTAssertEqual(wav["status"] as? String, "failed")
            XCTAssertEqual(wav["error"] as? String, "ffprobe not available")
        }
    }

    /// A frame sequence is probed once, on its first frame; ffprobe's image
    /// demuxer reports a default 25 fps for it, which must not be recorded.
    func testImageSequenceGetsNoInventedFrameRate() async throws {
        guard let ffprobe = builtFFprobe else { throw XCTSkip("needs scripts/ffprobe/build-ffprobe.sh") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let seq = root.appendingPathComponent("card/SEQ", isDirectory: true)
        try FileManager.default.createDirectory(at: seq, withIntermediateDirectories: true)
        for frame in 1...3 {
            try Self.png(width: 8, height: 6, to: seq.appendingPathComponent("plate.[1-3]000\(frame).png"))
        }

        let collector = LineCollector()
        let server = try CopydServer.open(
            home: CopydHome(root: root.appendingPathComponent("home")), out: collector.writer, ffprobe: ffprobe
        )
        try await server.startup(watchVolumes: false)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": root.appendingPathComponent("card").path, "destinations": [root.appendingPathComponent("nas").path],
            "label": "SEQ",
        ])
        XCTAssertTrue(started.ok, "\(started)")
        let ready = try await collector.waitFor { $0["event"] as? String == "metadataReady" }
        let records = try String(contentsOfFile: try XCTUnwrap(ready["metadataPath"] as? String), encoding: .utf8)
            .split(separator: "\n").map { try JSONLine.decode(String($0)) }.filter { $0["path"] != nil }

        XCTAssertEqual(records.count, 1, "one record for the whole sequence")
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record["clip"] as? String, "plate")
        XCTAssertEqual((record["sequence"] as? JSONObject)?["frames"] as? Int, 3)
        let fields = try XCTUnwrap(record["fields"] as? JSONObject)
        XCTAssertEqual(fields["width"] as? Int, 8)
        XCTAssertEqual(fields["durationFrames"] as? Int, 3)
        XCTAssertNil(fields["fps"], "no frame rate from a single frame")
        XCTAssertNil(fields["durationSeconds"])
    }

    // MARK: - Fixtures

    static let rmdXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <RMD>
          <Camera><Model>V-RAPTOR</Model><Serial>123456</Serial></Camera>
          <Clip><FrameRate>23.976</FrameRate><Width>8192</Width><Height>4320</Height><Timecode>01:00:00:00</Timecode></Clip>
        </RMD>
        """

    static func makeCard(at card: URL) throws {
        let fm = FileManager.default
        let rdc = card.appendingPathComponent("A001_C002_0101XX.RDC", isDirectory: true)
        try fm.createDirectory(at: rdc, withIntermediateDirectories: true)
        for segment in 1...3 {
            var bytes: [UInt8] = [0, 0, 0, 0x40] + Array("RED2".utf8)
            bytes += [UInt8](repeating: UInt8(segment), count: 4096)
            try Data(bytes).write(to: rdc.appendingPathComponent("A001_C002_0101XX_00\(segment).R3D"))
        }
        try Data(rmdXML.utf8).write(to: rdc.appendingPathComponent("A001_C002_0101XX.RMD"))

        let sound = card.appendingPathComponent("SOUND", isDirectory: true)
        try fm.createDirectory(at: sound, withIntermediateDirectories: true)
        try wav(seconds: 0.25).write(to: sound.appendingPathComponent("SOUND_001.WAV"))

        let dcim = card.appendingPathComponent("DCIM", isDirectory: true)
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        try png(width: 8, height: 6, to: dcim.appendingPathComponent("IMG_0001.PNG"))
    }

    /// 16-bit stereo 48 kHz PCM silence.
    static func wav(seconds: Double) -> Data {
        let rate: UInt32 = 48_000, channels: UInt16 = 2, bits: UInt16 = 16
        let dataSize = UInt32(Double(rate) * seconds) * UInt32(channels) * UInt32(bits / 8)
        var d = Data()
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); le(36 + dataSize); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(channels); le(rate)
        le(rate * UInt32(channels) * UInt32(bits / 8)); le(channels * bits / 8); le(bits)
        d.append(contentsOf: Array("data".utf8)); le(dataSize)
        d.append(Data(count: Int(dataSize)))
        return d
    }

    static func png(width: Int, height: Int, to url: URL) throws {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
