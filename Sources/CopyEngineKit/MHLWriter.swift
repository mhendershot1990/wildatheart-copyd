import Foundation

/// One verified file to record in an ASC-MHL generation manifest.
public struct MHLEntry: Sendable, Equatable {
    /// Path relative to the destination root, using `/` separators.
    public let relativePath: String
    public let sizeBytes: Int64
    /// Every hash computed for this entry, keyed by algorithm. In practice
    /// always contains `.xxh64` (the always-on primary), but nothing here
    /// enforces that structurally.
    public let hashes: [HashAlgorithm: String]
    public let hashDate: Date

    public init(relativePath: String, sizeBytes: Int64, hashes: [HashAlgorithm: String], hashDate: Date) {
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.hashes = hashes
        self.hashDate = hashDate
    }

    /// Back-compat convenience for every pre-V2-M4 call site, which only ever
    /// carried a single `xxh64` digest.
    public init(relativePath: String, sizeBytes: Int64, xxh64: String, hashDate: Date) {
        self.init(relativePath: relativePath, sizeBytes: sizeBytes, hashes: [.xxh64: xxh64], hashDate: hashDate)
    }

    /// Convenience accessor mirroring the pre-M4 field, for existing readers
    /// that only ever cared about the primary hash.
    public var xxh64: String { hashes[.xxh64] ?? "" }
}

/// Identifies the tool/host/operator that produced a generation manifest.
public struct MHLCreatorInfo: Sendable, Equatable {
    public let toolName: String
    public let toolVersion: String
    public let hostname: String
    public let creationDate: Date
    /// V2-M5: `AppSettings.operatorName`, if the user has set one — a
    /// separate `<username>` element alongside `hostname`, per the
    /// milestone's "add it as a separate element, keep hostname" note.
    /// `nil`/empty skips the element entirely rather than writing one with
    /// empty text.
    public let operatorName: String?

    public init(
        toolName: String,
        toolVersion: String,
        hostname: String,
        creationDate: Date,
        operatorName: String? = nil
    ) {
        self.toolName = toolName
        self.toolVersion = toolVersion
        self.hostname = hostname
        self.creationDate = creationDate
        self.operatorName = operatorName
    }
}

/// Writes ASC-MHL (https://github.com/ascmitc/mhl) hash-manifest generations to a
/// destination root's `ascmhl/` folder, plus the per-root chain file that links
/// every generation written there.
///
/// V2-M4: fetched real examples from the ascmhl repo
/// (`examples/scenarios/Output/scenario_02/file_server/A002R2EC/ascmhl/`,
/// generations `0001_...mhl`/`0002_...mhl` + `ascmhl_chain.xml`) and the
/// schema (`xsd/ASCMHL.xsd`) to confirm every element/attribute name used
/// below:
/// - Generation file: `hashlist` (version="2.0", xmlns
///   `urn:ASC:MHL:v2.0`) > `creatorinfo` (creationdate/hostname/tool) +
///   `hashes` > `hash` > `path` (size + lastmodificationdate attrs, though
///   this app doesn't track per-file mod dates) + one element per computed
///   algorithm (`action="original"` on first appearance, `"verified"` on a
///   later generation that re-lists the same relative path — confirmed by
///   `scenario_02`'s generation 2, which flips every carried-over file's
///   `xxh64` `action` to `"verified"`) with `hashdate`.
/// - Chain file: real ascmhl chains a `c4`-hashed `ascmhldirectory` document
///   (xmlns `urn:ASC:MHL:DIRECTORY:v2.0`) of `<hashlist sequencenr="N">`
///   entries, each naming a generation file's path and its whole-file C4 id
///   — this now matches exactly (previously a deliberate v1-of-this-app
///   simplification keyed on this project's own xxh64 hasher instead).
///   Backward compatibility: appending into an EXISTING chain file whose root
///   is still that old simplified `hashchain` continues in that old format
///   (so a v1-of-this-app library keeps working); a new/absent chain always
///   gets the real spec format.
public enum MHLWriter {
    /// This app's ASC-MHL tool-version string, per the milestone spec.
    public static let toolVersion = "0.1"

    private static let ascmhlNamespace = "urn:ASC:MHL:v2.0"
    private static let chainFileName = "ascmhl_chain.xml"

    /// Writes the next generation manifest for `destinationRoot` (creating
    /// `ascmhl/` if needed), then appends a matching entry to that root's
    /// `ascmhl_chain.xml`. Returns the generation file's URL.
    public static func writeGeneration(
        destinationRoot: URL,
        entries: [MHLEntry],
        creatorInfo: MHLCreatorInfo
    ) throws -> URL {
        let sorted = entries.sorted { $0.relativePath < $1.relativePath }
        return try writeGeneration(destinationRoot: destinationRoot, creatorInfo: creatorInfo) { emit in
            for entry in sorted { try emit(entry) }
        }
    }

    /// wah-copyd (M2): streaming form. `produceEntries` is called once with
    /// an `emit` closure and should emit every entry (in the order they
    /// should appear — callers stream them sorted by path from a database
    /// cursor). Each entry is written straight to disk, so memory no longer
    /// grows with the entry count: the old version built a full
    /// `XMLDocument` DOM of every entry (and re-parsed every earlier
    /// generation as a DOM) before writing anything.
    ///
    /// The file is written to a temp name and renamed into place, then
    /// recorded in the chain file.
    public static func writeGeneration(
        destinationRoot: URL,
        creatorInfo: MHLCreatorInfo,
        produceEntries: (_ emit: (MHLEntry) throws -> Void) throws -> Void
    ) throws -> URL {
        let fm = FileManager.default
        let ascmhlDir = destinationRoot.appendingPathComponent("ascmhl", isDirectory: true)
        try fm.createDirectory(at: ascmhlDir, withIntermediateDirectories: true)

        let sequenceNumber = try nextGenerationSequenceNumber(in: ascmhlDir)
        let destFolderName = sanitizeForFilename(destinationRoot.lastPathComponent)

        let filenameDateFormatter = DateFormatter()
        filenameDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        filenameDateFormatter.timeZone = .current
        filenameDateFormatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let timestamp = filenameDateFormatter.string(from: creatorInfo.creationDate)

        let generationFileName = String(format: "%04d_%@_%@.mhl", sequenceNumber, destFolderName, timestamp)
        let generationURL = ascmhlDir.appendingPathComponent(generationFileName)
        let tempURL = ascmhlDir.appendingPathComponent(".\(generationFileName).tmp")

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.timeZone = .current
        isoFormatter.formatOptions = [.withInternetDateTime]

        // "Was this path already recorded in an earlier generation in this
        // folder" (action="original" vs "verified"): collected with a
        // streaming parser — a set of path strings, not a DOM per generation.
        let previouslySeenPaths = previouslySeenRelativePaths(in: ascmhlDir)

        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        var xml = XMLStreamWriter(handle: handle)
        do {
            try writeHeader(&xml, creatorInfo: creatorInfo, dateFormatter: isoFormatter)
            try produceEntries { entry in
                try writeEntry(&xml, entry: entry, dateFormatter: isoFormatter, previouslySeenPaths: previouslySeenPaths)
            }
            try xml.line(1, "</hashes>")
            try xml.line(0, "</hashlist>")
            try xml.flush()
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(at: tempURL)
            throw error
        }
        try? fm.removeItem(at: generationURL)
        try fm.moveItem(at: tempURL, to: generationURL)

        try appendChainEntry(generationURL: generationURL, generationFileName: generationFileName, in: ascmhlDir)

        return generationURL
    }

    // MARK: - Generation XML (streamed)

    private static func writeHeader(
        _ xml: inout XMLStreamWriter,
        creatorInfo: MHLCreatorInfo,
        dateFormatter: ISO8601DateFormatter
    ) throws {
        try xml.line(0, #"<?xml version="1.0" encoding="UTF-8"?>"#)
        try xml.line(0, #"<hashlist version="2.0" xmlns="\#(ascmhlNamespace)">"#)
        try xml.line(1, "<creatorinfo>")
        try xml.element(2, "creationdate", text: dateFormatter.string(from: creatorInfo.creationDate))
        try xml.element(2, "hostname", text: creatorInfo.hostname)
        if let operatorName = creatorInfo.operatorName, !operatorName.isEmpty {
            try xml.element(2, "username", text: operatorName)
        }
        try xml.element(2, "tool", attributes: [("version", creatorInfo.toolVersion)], text: creatorInfo.toolName)
        try xml.line(1, "</creatorinfo>")
        try xml.line(1, "<hashes>")
    }

    private static func writeEntry(
        _ xml: inout XMLStreamWriter,
        entry: MHLEntry,
        dateFormatter: ISO8601DateFormatter,
        previouslySeenPaths: Set<String>
    ) throws {
        // A path already present in an earlier generation in this folder
        // is being re-verified, not recorded for the first time.
        let action = previouslySeenPaths.contains(entry.relativePath) ? "verified" : "original"
        let hashDateString = dateFormatter.string(from: entry.hashDate)
        try xml.line(2, "<hash>")
        try xml.element(3, "path", attributes: [("size", String(entry.sizeBytes))], text: entry.relativePath)
        for algo in HashAlgorithm.mhlWriteOrder {
            guard let value = entry.hashes[algo] else { continue }
            try xml.element(
                3, algo.mhlElementName, attributes: [("action", action), ("hashdate", hashDateString)], text: value
            )
        }
        try xml.line(2, "</hash>")
    }

    private static func previouslySeenRelativePaths(in ascmhlDir: URL) -> Set<String> {
        guard let contents = try? FileManager.default.contentsOfDirectory(at: ascmhlDir, includingPropertiesForKeys: nil) else {
            return []
        }
        var seen: Set<String> = []
        for url in contents where url.pathExtension == "mhl" {
            autoreleasepool {
                MHLPathCollector.collect(from: url, into: &seen)
            }
        }
        return seen
    }

    // MARK: - Chain file

    /// Which shape a root's `ascmhl_chain.xml` is written in. `.specC4` is
    /// the real ascmhl format (`ascmhldirectory` root, C4-hashed generation
    /// entries) and is used for any new-or-absent chain file; `.legacySimplified`
    /// is this app's pre-M4 format (`hashchain` root, xxh64-hashed entries),
    /// preserved only when appending into a chain file that's already in it.
    private enum ChainFormat {
        case specC4
        case legacySimplified
    }

    private struct ChainEntry {
        let sequenceNumber: Int
        let path: String
        let hashValue: String
    }

    /// Detects an existing chain file's format from its root element name.
    /// Anything unreadable/unrecognized falls back to `.specC4` — the
    /// simplest choice, since that's also what a brand-new chain gets.
    private static func detectChainFormat(at url: URL) -> ChainFormat {
        guard let data = try? Data(contentsOf: url),
              let document = try? XMLDocument(data: data, options: []),
              let root = document.rootElement() else {
            return .specC4
        }
        return root.name == "hashchain" ? .legacySimplified : .specC4
    }

    private static func appendChainEntry(generationURL: URL, generationFileName: String, in ascmhlDir: URL) throws {
        let chainURL = ascmhlDir.appendingPathComponent(chainFileName)
        let format = FileManager.default.fileExists(atPath: chainURL.path) ? detectChainFormat(at: chainURL) : .specC4

        var chainEntries = readChainEntries(at: chainURL, format: format)
        let nextChainSequence = (chainEntries.map(\.sequenceNumber).max() ?? 0) + 1
        let generationHash = format == .specC4 ? hashFileC4(at: generationURL) : hashFileXXH64(at: generationURL)
        chainEntries.append(
            ChainEntry(sequenceNumber: nextChainSequence, path: generationFileName, hashValue: generationHash)
        )
        try writeChainDocument(entries: chainEntries, format: format, to: chainURL)
    }

    /// The per-format hash-value element name inside a chain's `<hashlist>` entry.
    private static func hashElementName(for format: ChainFormat) -> String {
        format == .specC4 ? "c4" : "xxh64"
    }

    private static func readChainEntries(at url: URL, format: ChainFormat) -> [ChainEntry] {
        guard let data = try? Data(contentsOf: url),
              let document = try? XMLDocument(data: data, options: []),
              let root = document.rootElement() else {
            return []
        }
        let hashValueElementName = hashElementName(for: format)
        var entries: [ChainEntry] = []
        for hashlistElement in root.elements(forName: "hashlist") {
            guard let sequenceString = hashlistElement.attribute(forName: "sequencenr")?.stringValue,
                  let sequenceNumber = Int(sequenceString) else { continue }
            let path = hashlistElement.elements(forName: "path").first?.stringValue ?? ""
            let hashValue = hashlistElement.elements(forName: hashValueElementName).first?.stringValue ?? ""
            entries.append(ChainEntry(sequenceNumber: sequenceNumber, path: path, hashValue: hashValue))
        }
        return entries.sorted { $0.sequenceNumber < $1.sequenceNumber }
    }

    private static func writeChainDocument(entries: [ChainEntry], format: ChainFormat, to url: URL) throws {
        let root: XMLElement
        switch format {
        case .specC4:
            root = XMLElement(name: "ascmhldirectory")
            root.addAttribute(XMLNode.attribute(withName: "xmlns", stringValue: "urn:ASC:MHL:DIRECTORY:v2.0") as! XMLNode)
        case .legacySimplified:
            root = XMLElement(name: "hashchain")
            root.addAttribute(XMLNode.attribute(withName: "version", stringValue: "2.0") as! XMLNode)
            root.addAttribute(XMLNode.attribute(withName: "xmlns", stringValue: ascmhlNamespace) as! XMLNode)
        }

        let hashValueElementName = hashElementName(for: format)
        for entry in entries {
            let hashlistElement = XMLElement(name: "hashlist")
            hashlistElement.addAttribute(
                XMLNode.attribute(withName: "sequencenr", stringValue: String(entry.sequenceNumber)) as! XMLNode
            )
            hashlistElement.addChild(XMLElement(name: "path", stringValue: entry.path))
            hashlistElement.addChild(XMLElement(name: hashValueElementName, stringValue: entry.hashValue))
            root.addChild(hashlistElement)
        }

        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        try document.xmlData(options: .nodePrettyPrint).write(to: url, options: .atomic)
    }

    // MARK: - Helpers

    /// Scans `ascmhlDir` for existing `NNNN_*.mhl` generation files and returns
    /// one past the highest 4-digit prefix found (`1` if none exist).
    private static func nextGenerationSequenceNumber(in ascmhlDir: URL) throws -> Int {
        let contents = try FileManager.default.contentsOfDirectory(
            at: ascmhlDir,
            includingPropertiesForKeys: nil
        )
        var maxSequence = 0
        for url in contents where url.pathExtension == "mhl" {
            let name = url.lastPathComponent
            let prefix = name.prefix(4)
            guard prefix.count == 4, let sequence = Int(prefix), name.dropFirst(4).hasPrefix("_") else { continue }
            maxSequence = max(maxSequence, sequence)
        }
        return maxSequence + 1
    }

    /// Replaces characters unsafe in filenames (path/volume separators, wildcard
    /// glob characters, and control characters) with `_`.
    private static let unsafeFilenameCharacters = CharacterSet(charactersIn: "/\\:*?\"<>|")
        .union(.controlCharacters)

    private static func sanitizeForFilename(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map {
            unsafeFilenameCharacters.contains($0) ? "_" : $0
        }))
    }

    private static func hashFileXXH64(at url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        let hasher = StreamingXXH64()
        hasher.update(data)
        return hasher.hexDigest
    }

    /// Whole-file C4 id of a generation file's bytes, used by the real ascmhl
    /// chain format to reference each generation.
    private static func hashFileC4(at url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        let hasher = StreamingC4()
        hasher.update(data)
        return hasher.finalizeC4()
    }
}

/// Minimal streaming XML writer for MHL generation files: indented lines,
/// escaped text/attributes, buffered ~256 KiB writes.
struct XMLStreamWriter {
    let handle: FileHandle
    private var pending = Data()

    init(handle: FileHandle) {
        self.handle = handle
    }

    mutating func line(_ depth: Int, _ text: String) throws {
        pending.append(contentsOf: Array(String(repeating: "  ", count: depth).utf8))
        pending.append(contentsOf: Array(text.utf8))
        pending.append(0x0A)
        if pending.count >= 256 * 1024 { try flush() }
    }

    mutating func element(_ depth: Int, _ name: String, attributes: [(String, String)] = [], text: String) throws {
        var open = "<" + name
        for (key, value) in attributes {
            open += " \(key)=\"\(Self.escape(value, quotes: true))\""
        }
        try line(depth, open + ">" + Self.escape(text, quotes: false) + "</" + name + ">")
    }

    mutating func flush() throws {
        guard !pending.isEmpty else { return }
        try handle.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
    }

    static func escape(_ text: String, quotes: Bool) -> String {
        guard text.contains(where: { $0 == "&" || $0 == "<" || $0 == ">" || $0 == "\"" || $0 == "'" }) else { return text }
        var out = ""
        out.reserveCapacity(text.count + 16)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"" where quotes: out += "&quot;"
            case "'" where quotes: out += "&apos;"
            default: out.append(character)
            }
        }
        return out
    }
}

/// SAX collector for every `<hashes><hash><path>` value in an MHL file.
final class MHLPathCollector: NSObject, XMLParserDelegate {
    private var inPath = false
    private var current = ""
    private var paths: [String] = []

    static func collect(from url: URL, into set: inout Set<String>) {
        guard let parser = XMLParser(contentsOf: url) else { return }
        let collector = MHLPathCollector()
        parser.delegate = collector
        parser.parse()
        set.formUnion(collector.paths)
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "path" {
            inPath = true
            current = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inPath { current += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "path", inPath {
            paths.append(current)
            inPath = false
        }
    }
}
