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

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.timeZone = .current
        isoFormatter.formatOptions = [.withInternetDateTime]

        // Simplest correct approach for "was this path already recorded in an
        // earlier generation" (per the milestone's action="original" vs
        // "verified" rule): re-parse every existing `*.mhl` generation file
        // in this folder and collect every `<path>` it lists. O(existing
        // generations x their entries) on every write — no cache of
        // previously-seen paths is kept across calls — which is fine at the
        // generation counts a single destination root accumulates, but would
        // not scale to a folder with hundreds of prior generations.
        let previouslySeenPaths = previouslySeenRelativePaths(in: ascmhlDir)

        let xmlData = buildGenerationXML(
            entries: entries,
            creatorInfo: creatorInfo,
            dateFormatter: isoFormatter,
            previouslySeenPaths: previouslySeenPaths
        )
        try xmlData.write(to: generationURL, options: .atomic)

        try appendChainEntry(generationURL: generationURL, generationFileName: generationFileName, in: ascmhlDir)

        return generationURL
    }

    // MARK: - Generation XML

    private static func buildGenerationXML(
        entries: [MHLEntry],
        creatorInfo: MHLCreatorInfo,
        dateFormatter: ISO8601DateFormatter,
        previouslySeenPaths: Set<String>
    ) -> Data {
        let root = XMLElement(name: "hashlist")
        root.addAttribute(XMLNode.attribute(withName: "version", stringValue: "2.0") as! XMLNode)
        root.addAttribute(XMLNode.attribute(withName: "xmlns", stringValue: ascmhlNamespace) as! XMLNode)

        let creatorInfoElement = XMLElement(name: "creatorinfo")
        creatorInfoElement.addChild(
            XMLElement(name: "creationdate", stringValue: dateFormatter.string(from: creatorInfo.creationDate))
        )
        creatorInfoElement.addChild(XMLElement(name: "hostname", stringValue: creatorInfo.hostname))
        if let operatorName = creatorInfo.operatorName, !operatorName.isEmpty {
            creatorInfoElement.addChild(XMLElement(name: "username", stringValue: operatorName))
        }
        let toolElement = XMLElement(name: "tool", stringValue: creatorInfo.toolName)
        toolElement.addAttribute(XMLNode.attribute(withName: "version", stringValue: creatorInfo.toolVersion) as! XMLNode)
        creatorInfoElement.addChild(toolElement)
        root.addChild(creatorInfoElement)

        let hashesElement = XMLElement(name: "hashes")
        for entry in entries.sorted(by: { $0.relativePath < $1.relativePath }) {
            let hashElement = XMLElement(name: "hash")

            let pathElement = XMLElement(name: "path", stringValue: entry.relativePath)
            pathElement.addAttribute(XMLNode.attribute(withName: "size", stringValue: String(entry.sizeBytes)) as! XMLNode)
            hashElement.addChild(pathElement)

            // A path already present in an earlier generation in this folder
            // is being re-verified, not recorded for the first time.
            let action = previouslySeenPaths.contains(entry.relativePath) ? "verified" : "original"
            let hashDateString = dateFormatter.string(from: entry.hashDate)

            for algo in HashAlgorithm.mhlWriteOrder {
                guard let value = entry.hashes[algo] else { continue }
                let algoElement = XMLElement(name: algo.mhlElementName, stringValue: value)
                algoElement.addAttribute(XMLNode.attribute(withName: "action", stringValue: action) as! XMLNode)
                algoElement.addAttribute(XMLNode.attribute(withName: "hashdate", stringValue: hashDateString) as! XMLNode)
                hashElement.addChild(algoElement)
            }

            hashesElement.addChild(hashElement)
        }
        root.addChild(hashesElement)

        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        return document.xmlData(options: .nodePrettyPrint)
    }

    /// Every relative path recorded by any existing generation file already
    /// in `ascmhlDir` (the chain file itself has no `<path>` elements of this
    /// shape, so it's naturally excluded by only reading `*.mhl` files).
    private static func previouslySeenRelativePaths(in ascmhlDir: URL) -> Set<String> {
        guard let contents = try? FileManager.default.contentsOfDirectory(at: ascmhlDir, includingPropertiesForKeys: nil) else {
            return []
        }
        var seen: Set<String> = []
        for url in contents where url.pathExtension == "mhl" {
            guard let data = try? Data(contentsOf: url),
                  let document = try? XMLDocument(data: data, options: []),
                  let root = document.rootElement() else { continue }
            let hashElements = root.elements(forName: "hashes").first?.elements(forName: "hash") ?? []
            for hashElement in hashElements {
                if let path = hashElement.elements(forName: "path").first?.stringValue {
                    seen.insert(path)
                }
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
