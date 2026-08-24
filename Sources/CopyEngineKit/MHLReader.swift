import Foundation

/// One file entry read back out of an MHL manifest (either ASC-MHL v2 or
/// legacy v1), regardless of which format it came from.
public struct MHLReadEntry: Sendable, Equatable {
    public let relativePath: String
    /// `nil` only if the manifest genuinely omitted a size for this entry —
    /// every format this reader understands normally includes one.
    public let sizeBytes: Int64?
    public let hashes: [HashAlgorithm: String]

    public init(relativePath: String, sizeBytes: Int64?, hashes: [HashAlgorithm: String]) {
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.hashes = hashes
    }
}

/// The parsed contents of one manifest file: every entry, plus whatever
/// creator/date metadata that format carries.
public struct MHLReadResult: Sendable {
    public let entries: [MHLReadEntry]
    public let toolName: String?
    public let creationDate: Date?

    public init(entries: [MHLReadEntry], toolName: String? = nil, creationDate: Date? = nil) {
        self.entries = entries
        self.toolName = toolName
        self.creationDate = creationDate
    }
}

public enum MHLReaderError: Error, Sendable, Equatable {
    case unreadable(String)
    case unrecognizedFormat(String)
    case noGenerationFound(String)
}

/// Reads back both manifest formats `CopyEngineKit` produces (and stock
/// ascmhl-tool / MHL-v1-tool output, since both are ordinary XML in the same
/// shapes): ASC-MHL v2 generation files (`MHLWriter`'s output) and legacy MHL
/// v1 files (`MHLLegacyWriter`'s output). Used by V2-M4's `mhlVerify` job mode
/// to load an external manifest's expected hashes.
public enum MHLReader {
    /// Reads a single manifest file at `url`, auto-detecting v1 vs v2 from
    /// the root `<hashlist version="...">` attribute.
    public static func read(fileAt url: URL) throws -> MHLReadResult {
        guard let data = try? Data(contentsOf: url) else {
            throw MHLReaderError.unreadable(url.path)
        }
        guard let document = try? XMLDocument(data: data, options: []), let root = document.rootElement(),
              root.name == "hashlist" else {
            throw MHLReaderError.unrecognizedFormat(url.path)
        }
        let version = root.attribute(forName: "version")?.stringValue ?? ""
        if version.hasPrefix("1") {
            return parseV1(root: root)
        }
        // Anything else recognized as `hashlist` (the real schema fixes
        // version at "2.0") is parsed as an ASC-MHL v2 generation file.
        return parseV2(root: root)
    }

    /// For an `ascmhl` folder: reads the LATEST generation file (highest
    /// `NNNN_` prefix) — that's the folder's authoritative current manifest,
    /// since every earlier generation is superseded by it.
    public static func readLatestGeneration(ascmhlFolder: URL) throws -> MHLReadResult {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: ascmhlFolder, includingPropertiesForKeys: nil
        ) else {
            throw MHLReaderError.noGenerationFound(ascmhlFolder.path)
        }
        let generationFiles = contents.filter { $0.pathExtension == "mhl" }
        guard let latest = generationFiles.max(by: { sequenceNumber(of: $0) < sequenceNumber(of: $1) }) else {
            throw MHLReaderError.noGenerationFound(ascmhlFolder.path)
        }
        return try read(fileAt: latest)
    }

    /// Same `NNNN_...` leading-4-digit convention `MHLWriter` uses to name
    /// generation files; `0` (sorts first) for anything that doesn't match.
    private static func sequenceNumber(of url: URL) -> Int {
        let name = url.lastPathComponent
        let prefix = name.prefix(4)
        guard prefix.count == 4, let sequence = Int(prefix), name.dropFirst(4).hasPrefix("_") else { return 0 }
        return sequence
    }

    // MARK: - ASC-MHL v2 generation files

    private static func parseV2(root: XMLElement) -> MHLReadResult {
        let creatorInfo = root.elements(forName: "creatorinfo").first
        let toolName = creatorInfo?.elements(forName: "tool").first?.stringValue
        let creationDate = creatorInfo?.elements(forName: "creationdate").first?.stringValue.flatMap(parseISO8601)

        let hashElements = root.elements(forName: "hashes").first?.elements(forName: "hash") ?? []
        let entries = hashElements.compactMap { hashElement -> MHLReadEntry? in
            guard let pathElement = hashElement.elements(forName: "path").first,
                  let relativePath = pathElement.stringValue else { return nil }
            let sizeBytes = pathElement.attribute(forName: "size")?.stringValue.flatMap(Int64.init)
            var hashes: [HashAlgorithm: String] = [:]
            for algo in HashAlgorithm.allCases {
                if let value = hashElement.elements(forName: algo.mhlElementName).first?.stringValue {
                    hashes[algo] = value
                }
            }
            return MHLReadEntry(relativePath: relativePath, sizeBytes: sizeBytes, hashes: hashes)
        }
        return MHLReadResult(entries: entries, toolName: toolName, creationDate: creationDate)
    }

    // MARK: - MHL v1 files

    /// v1's alternate `xxhash64be` (big-endian hex) element is read into
    /// `.xxh64` too, for read compatibility with third-party v1 files that
    /// used it — but this does NOT byte-swap the digest, so a `be`-recorded
    /// value won't actually match this app's own little-endian `xxh64`
    /// output. Simplest choice for M4: an `mhlVerify` job against such a
    /// file reports a mismatch rather than silently comparing mismatched
    /// byte orders as equal.
    private static let v1ElementNames: [(String, HashAlgorithm)] = [
        ("md5", .md5), ("sha1", .sha1), ("xxhash64", .xxh64), ("xxhash64be", .xxh64),
    ]

    private static func parseV1(root: XMLElement) -> MHLReadResult {
        let creatorInfo = root.elements(forName: "creatorinfo").first
        let toolName = creatorInfo?.elements(forName: "tool").first?.stringValue
        let creationDate = creatorInfo?.elements(forName: "startdate").first?.stringValue.flatMap(parseV1Date)

        // Real v1 files list `<hash>` elements directly under the root —
        // there is no `<hashes>` wrapper, unlike ASC-MHL v2.
        let entries = root.elements(forName: "hash").compactMap { hashElement -> MHLReadEntry? in
            guard let relativePath = hashElement.elements(forName: "file").first?.stringValue else { return nil }
            let sizeBytes = hashElement.elements(forName: "size").first?.stringValue.flatMap(Int64.init)
            var hashes: [HashAlgorithm: String] = [:]
            for (elementName, algo) in v1ElementNames {
                if let value = hashElement.elements(forName: elementName).first?.stringValue {
                    hashes[algo] = value
                }
            }
            return MHLReadEntry(relativePath: relativePath, sizeBytes: sizeBytes, hashes: hashes)
        }
        return MHLReadResult(entries: entries, toolName: toolName, creationDate: creationDate)
    }

    // MARK: - Date parsing

    private static func parseISO8601(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }

    /// v1's `startdate`/`finishdate` are plain `yyyy-MM-dd'T'HH:mm:ss'Z'` UTC,
    /// as written by `MHLLegacyWriter` and every real fixture this app
    /// fetched — tried first, falling back to full ISO 8601 for any producer
    /// that included an explicit numeric offset instead of `Z`.
    private static func parseV1Date(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        if let date = formatter.date(from: string) { return date }
        return parseISO8601(string)
    }
}
