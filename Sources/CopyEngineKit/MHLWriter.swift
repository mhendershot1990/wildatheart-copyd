import Foundation

/// One verified file to record in an ASC-MHL generation manifest.
public struct MHLEntry: Sendable, Equatable {
    /// Path relative to the destination root, using `/` separators.
    public let relativePath: String
    public let sizeBytes: Int64
    /// 16 lowercase hex characters — the same digest recorded as the task's
    /// `sourceXXH64` / the file's verified hash.
    public let xxh64: String
    public let hashDate: Date

    public init(relativePath: String, sizeBytes: Int64, xxh64: String, hashDate: Date) {
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.xxh64 = xxh64
        self.hashDate = hashDate
    }
}

/// Identifies the tool/host that produced a generation manifest.
public struct MHLCreatorInfo: Sendable, Equatable {
    public let toolName: String
    public let toolVersion: String
    public let hostname: String
    public let creationDate: Date

    public init(toolName: String, toolVersion: String, hostname: String, creationDate: Date) {
        self.toolName = toolName
        self.toolVersion = toolVersion
        self.hostname = hostname
        self.creationDate = creationDate
    }
}

/// Writes ASC-MHL (https://github.com/ascmitc/mhl) hash-manifest generations to a
/// destination root's `ascmhl/` folder, plus the per-root chain file that links
/// every generation written there.
///
/// Generation-file element names/attributes (`hashlist`/`creatorinfo`/`hashes`/
/// `hash`/`path`/`xxh64` with `action="original"` + `hashdate`, and the
/// `NNNN_<folder>_<timestamp>.mhl` filename convention) were checked against a real
/// example in the ascmhl repo
/// (examples/scenarios/Output/scenario_01/travel_01/A002R2EC/ascmhl/) and match.
/// The chain file here is a deliberate simplification: the real ascmhl tool chains
/// generations with a `c4`-hashed `ascmhldirectory` document
/// (xmlns `urn:ASC:MHL:DIRECTORY:v2.0`); this milestone instead specifies (and its
/// tests verify) a simpler `hashchain`/`xxh64` chain keyed on this project's own
/// xxh64 hasher, so that structure is used as given rather than the real one.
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

        let xmlData = buildGenerationXML(entries: entries, creatorInfo: creatorInfo, dateFormatter: isoFormatter)
        try xmlData.write(to: generationURL, options: .atomic)

        let generationHash = hashFile(at: generationURL)
        let chainURL = ascmhlDir.appendingPathComponent(chainFileName)
        var chainEntries = readChainEntries(at: chainURL)
        let nextChainSequence = (chainEntries.map(\.sequenceNumber).max() ?? 0) + 1
        chainEntries.append(
            ChainEntry(sequenceNumber: nextChainSequence, path: generationFileName, xxh64: generationHash)
        )
        try writeChainDocument(entries: chainEntries, to: chainURL)

        return generationURL
    }

    // MARK: - Generation XML

    private static func buildGenerationXML(
        entries: [MHLEntry],
        creatorInfo: MHLCreatorInfo,
        dateFormatter: ISO8601DateFormatter
    ) -> Data {
        let root = XMLElement(name: "hashlist")
        root.addAttribute(XMLNode.attribute(withName: "version", stringValue: "2.0") as! XMLNode)
        root.addAttribute(XMLNode.attribute(withName: "xmlns", stringValue: ascmhlNamespace) as! XMLNode)

        let creatorInfoElement = XMLElement(name: "creatorinfo")
        creatorInfoElement.addChild(
            XMLElement(name: "creationdate", stringValue: dateFormatter.string(from: creatorInfo.creationDate))
        )
        creatorInfoElement.addChild(XMLElement(name: "hostname", stringValue: creatorInfo.hostname))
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

            let xxh64Element = XMLElement(name: "xxh64", stringValue: entry.xxh64)
            xxh64Element.addAttribute(XMLNode.attribute(withName: "action", stringValue: "original") as! XMLNode)
            xxh64Element.addAttribute(
                XMLNode.attribute(withName: "hashdate", stringValue: dateFormatter.string(from: entry.hashDate)) as! XMLNode
            )
            hashElement.addChild(xxh64Element)

            hashesElement.addChild(hashElement)
        }
        root.addChild(hashesElement)

        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        return document.xmlData(options: .nodePrettyPrint)
    }

    // MARK: - Chain file

    private struct ChainEntry {
        let sequenceNumber: Int
        let path: String
        let xxh64: String
    }

    private static func readChainEntries(at url: URL) -> [ChainEntry] {
        guard let data = try? Data(contentsOf: url),
              let document = try? XMLDocument(data: data, options: []),
              let root = document.rootElement() else {
            return []
        }
        var entries: [ChainEntry] = []
        for hashlistElement in root.elements(forName: "hashlist") {
            guard let sequenceString = hashlistElement.attribute(forName: "sequencenr")?.stringValue,
                  let sequenceNumber = Int(sequenceString) else { continue }
            let path = hashlistElement.elements(forName: "path").first?.stringValue ?? ""
            let xxh64 = hashlistElement.elements(forName: "xxh64").first?.stringValue ?? ""
            entries.append(ChainEntry(sequenceNumber: sequenceNumber, path: path, xxh64: xxh64))
        }
        return entries.sorted { $0.sequenceNumber < $1.sequenceNumber }
    }

    private static func writeChainDocument(entries: [ChainEntry], to url: URL) throws {
        let root = XMLElement(name: "hashchain")
        root.addAttribute(XMLNode.attribute(withName: "version", stringValue: "2.0") as! XMLNode)
        root.addAttribute(XMLNode.attribute(withName: "xmlns", stringValue: ascmhlNamespace) as! XMLNode)

        for entry in entries {
            let hashlistElement = XMLElement(name: "hashlist")
            hashlistElement.addAttribute(
                XMLNode.attribute(withName: "sequencenr", stringValue: String(entry.sequenceNumber)) as! XMLNode
            )
            hashlistElement.addChild(XMLElement(name: "path", stringValue: entry.path))
            hashlistElement.addChild(XMLElement(name: "xxh64", stringValue: entry.xxh64))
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

    private static func hashFile(at url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        let hasher = StreamingXXH64()
        hasher.update(data)
        return hasher.hexDigest
    }
}
