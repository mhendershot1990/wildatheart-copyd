import Foundation

/// Metadata for RAW formats ffmpeg can't fully read, taken from what the
/// camera writes alongside the essence — without vendor SDKs (those come
/// later; see the wildatheart roadmap):
///
/// - **RED**: the clip name convention (`A001_C002_0101XX` → reel `A001`),
///   plus any recognisable fields in the `.RMD` XML sidecar.
/// - **BRAW**: the `.sidecar` JSON written next to each clip.
///
/// The binary R3D header layout isn't publicly documented, so it is
/// deliberately not parsed; ffprobe handles original RED ONE (`RED1`) files.
public enum HeaderMetadata {
    /// Leaf key → value pairs from a sidecar (kept raw for the server's
    /// `metadata_json`), and the fields recognised among them.
    public struct Sidecar: Sendable {
        public var values: [String: String]
        public var fields: ProbeFields
    }

    // MARK: - RED clip names

    private static let redClipName = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: "^([A-Z])(\\d{3})_C(\\d{3})_(\\d{4})([A-Z0-9]{2})"
    )

    /// `A001_C002_0101XX[_001]` → reel `A001`.
    public static func redReel(fromClipName name: String) -> String? {
        let range = NSRange(name.startIndex..., in: name)
        guard let match = redClipName.firstMatch(in: name, range: range),
              let camera = Range(match.range(at: 1), in: name),
              let reel = Range(match.range(at: 2), in: name)
        else { return nil }
        return String(name[camera]) + String(name[reel])
    }

    // MARK: - Sidecars

    /// RED `.RMD` (XML): every leaf element's text, keyed by element name.
    public static func rmd(at url: URL) -> Sidecar? {
        guard let parser = XMLParser(contentsOf: url) else { return nil }
        let collector = LeafCollector()
        parser.delegate = collector
        guard parser.parse(), !collector.values.isEmpty else { return nil }
        return Sidecar(values: collector.values, fields: recognise(collector.values))
    }

    /// Blackmagic `.sidecar` (JSON): every scalar, keyed by its (flattened) key.
    public static func brawSidecar(at url: URL) -> Sidecar? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < 4 << 20,
              let object = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        var values: [String: String] = [:]
        flatten(object, prefix: "", into: &values)
        guard !values.isEmpty else { return nil }
        return Sidecar(values: values, fields: recognise(values))
    }

    private static func flatten(_ value: Any, prefix: String, into values: inout [String: String]) {
        if let dict = value as? [String: Any] {
            for (key, child) in dict { flatten(child, prefix: prefix.isEmpty ? key : "\(prefix).\(key)", into: &values) }
        } else if let array = value as? [Any] {
            for (index, child) in array.prefix(32).enumerated() { flatten(child, prefix: "\(prefix)[\(index)]", into: &values) }
        } else if values.count < 500 {
            values[prefix] = "\(value)"
        }
    }

    /// Maps commonly used key names (case- and separator-insensitive, on the
    /// last path component) to fields.
    static func recognise(_ values: [String: String]) -> ProbeFields {
        var fields = ProbeFields()
        for (key, value) in values {
            let name = normalise(key)
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            switch name {
            case "framerate", "fps", "sensorframerate", "projectframerate", "recordframerate":
                fields.fps = fields.fps ?? rationalFPS(trimmed)
            case "width", "framewidth", "resolutionwidth", "imagewidth":
                fields.width = fields.width ?? Int(trimmed)
            case "height", "frameheight", "resolutionheight", "imageheight":
                fields.height = fields.height ?? Int(trimmed)
            case "timecode", "starttimecode", "starttc", "abstc", "edgetc":
                fields.startTimecode = fields.startTimecode ?? (looksLikeTimecode(trimmed) ? trimmed : nil)
            case "cameraserial", "serial", "serialnumber", "cameraserialnumber":
                fields.cameraSerial = fields.cameraSerial ?? trimmed
            case "cameramodel", "model", "cameratype", "camera":
                fields.cameraModel = fields.cameraModel ?? trimmed
            case "reel", "reelname", "reelid":
                fields.reelName = fields.reelName ?? trimmed
            case "framecount", "frames", "totalframes":
                fields.durationFrames = fields.durationFrames ?? Int(trimmed)
            default:
                continue
            }
        }
        return fields
    }

    private static func normalise(_ key: String) -> String {
        let last = key.split(whereSeparator: { $0 == "." || $0 == "/" }).last.map(String.init) ?? key
        return last.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// `23.976` → `24000/1001`, `25` → `25/1`, `24000/1001` kept.
    static func rationalFPS(_ text: String) -> String? {
        if text.contains("/") { return FFprobe.fpsValue(text) != nil ? text : nil }
        guard let value = Double(text), value > 0, value < 1000 else { return nil }
        for base in [24.0, 30.0, 48.0, 60.0, 120.0] {
            if abs(value - base * 1000 / 1001) < 0.01 { return "\(Int(base) * 1000)/1001" }
        }
        if value == value.rounded() { return "\(Int(value))/1" }
        return "\(Int((value * 1000).rounded()))/1000"
    }

    private static func looksLikeTimecode(_ text: String) -> Bool {
        text.range(of: #"^\d{2}[:;]\d{2}[:;]\d{2}[:;]\d{2}$"#, options: .regularExpression) != nil
    }
}

/// SAX collector of leaf-element text (first occurrence of each name).
private final class LeafCollector: NSObject, XMLParserDelegate {
    var values: [String: String] = [:]
    private var stack: [String] = []
    private var text = ""

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
    ) {
        stack.append(elementName)
        text = ""
        // Attribute-style metadata (<FrameRate value="24"/>) counts too.
        for (key, value) in attributeDict where values.count < 500 {
            values[key.lowercased() == "value" ? elementName : "\(elementName).\(key)"] = value
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, values[elementName] == nil, values.count < 500 {
            values[elementName] = trimmed
        }
        text = ""
        stack.removeLast()
    }
}
