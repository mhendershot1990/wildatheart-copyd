import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// wah-copyd (M4): container/file format, identified from a file's first
/// bytes ("magic numbers") rather than trusted from its extension. The
/// extension only breaks ties the bytes can't (e.g. BRAW and ProRes are both
/// QuickTime containers; DNG is a TIFF).
public enum FileFormat: String, Sendable, Codable, CaseIterable {
    case r3d            // RED R3D ("RED1"/"RED2" atom)
    case braw           // Blackmagic RAW (QuickTime container, .braw)
    case crm            // Canon Cinema RAW Light (ISO-BMFF "crx " brand, .crm)
    case quicktime      // .mov and other "qt  "-brand / atom-structured files
    case mp4            // ISO-BMFF with an MP4 brand (XAVC S, H.264/H.265 cameras)
    case mxf            // SMPTE MXF (XAVC, X-OCN, XF-AVC, ARRI MXF)
    case arriraw        // ARRIRAW .ari / ARRIRAW HDE .arx frame
    case wav            // RIFF/RF64/BW64 WAVE (incl. BWF)
    case aiff
    case mp3
    case flac
    case dng
    case tiff
    case exr
    case dpx
    case jpeg
    case png
    case heic
    case unknown

    public var isRaw: Bool {
        self == .r3d || self == .braw || self == .crm || self == .arriraw
    }
}

public enum FormatSniffer {
    /// Bytes read from the start of a file. Enough for every signature here,
    /// including an MXF header partition preceded by a run-in.
    public static let headerLength = 64 * 1024

    /// Sniffs the file at `url` (reads at most `headerLength` bytes).
    public static func sniff(url: URL) -> FileFormat {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return .unknown }
        defer { close(fd) }
        var header = [UInt8](repeating: 0, count: headerLength)
        let count = header.withUnsafeMutableBytes { read(fd, $0.baseAddress, headerLength) }
        guard count > 0 else { return .unknown }
        return sniff(header: Array(header.prefix(count)), ext: url.pathExtension)
    }

    /// Pure classification from a header + extension (unit-testable).
    public static func sniff(header h: [UInt8], ext: String) -> FileFormat {
        let ext = ext.lowercased()

        if ascii(h, 4, 4) == "RED1" || ascii(h, 4, 4) == "RED2" { return .r3d }
        if let isobmff = isoBMFF(h, ext: ext) { return isobmff }
        if isMXF(h) { return .mxf }

        let riff = ascii(h, 0, 4)
        if ["RIFF", "RF64", "BW64"].contains(riff), ascii(h, 8, 4) == "WAVE" { return .wav }
        if riff == "FORM", ["AIFF", "AIFC"].contains(ascii(h, 8, 4)) { return .aiff }
        if ascii(h, 0, 4) == "fLaC" { return .flac }
        if ascii(h, 0, 3) == "ID3" || (h.count > 1 && h[0] == 0xFF && h[1] & 0xE0 == 0xE0 && ext == "mp3") { return .mp3 }

        if starts(h, [0x76, 0x2F, 0x31, 0x01]) { return .exr }
        if ascii(h, 0, 4) == "SDPX" || ascii(h, 0, 4) == "XPDS" { return .dpx }
        if starts(h, [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if starts(h, [0x89, 0x50, 0x4E, 0x47]) { return .png }
        if starts(h, [0x49, 0x49, 0x2A, 0x00]) || starts(h, [0x4D, 0x4D, 0x00, 0x2A]) {
            return ext == "dng" ? .dng : .tiff
        }
        // ARRIRAW frames begin with the ASCII magic "ARRI" followed by 0x12345678 (little-endian).
        if ascii(h, 0, 4) == "ARRI" { return .arriraw }
        // ARRIRAW HDE (.arx) frames begin with "CDXA" followed by
        // 0x12345678 stored big-endian (checked against real camera-original .arx files).
        if ascii(h, 0, 4) == "CDXA", h.count >= 8, Array(h[4..<8]) == [0x12, 0x34, 0x56, 0x78] { return .arriraw }
        return .unknown
    }

    // MARK: - Containers

    /// QuickTime / ISO-BMFF: a top-level atom type at offset 4.
    private static func isoBMFF(_ h: [UInt8], ext: String) -> FileFormat? {
        let atom = ascii(h, 4, 4)
        let topLevel: Set<String> = ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot", "uuid"]
        guard topLevel.contains(atom) else { return nil }
        let brand = atom == "ftyp" ? ascii(h, 8, 4) : ""
        if ext == "braw" { return .braw }
        if brand == "crx " || ext == "crm" { return .crm }
        if ["heic", "heix", "mif1", "msf1"].contains(brand) { return .heic }
        if brand.isEmpty || brand == "qt  " { return .quicktime }
        return ext == "mov" ? .quicktime : .mp4
    }

    /// SMPTE 377 header partition pack key: 06 0E 2B 34 02 05 01 01 0D 01 02 01 01 02,
    /// at offset 0 or after a run-in of up to 64 KiB.
    private static func isMXF(_ h: [UInt8]) -> Bool {
        let key: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02]
        guard h.count >= key.count else { return false }
        if Array(h[0..<key.count]) == key { return true }
        var i = 0
        while i + key.count <= h.count {
            if h[i] == 0x06, Array(h[i..<i + key.count]) == key { return true }
            i += 1
        }
        return false
    }

    // MARK: - Byte helpers

    private static func ascii(_ h: [UInt8], _ offset: Int, _ length: Int) -> String {
        guard h.count >= offset + length else { return "" }
        return String(decoding: h[offset..<offset + length], as: UTF8.self)
    }

    private static func starts(_ h: [UInt8], _ prefix: [UInt8]) -> Bool {
        h.count >= prefix.count && Array(h[0..<prefix.count]) == prefix
    }
}
