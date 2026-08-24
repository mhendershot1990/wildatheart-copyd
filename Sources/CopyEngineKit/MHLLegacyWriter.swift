import Foundation

/// Errors `MHLLegacyWriter.write` can throw.
public enum MHLLegacyWriterError: Error, Sendable, Equatable {
    /// None of the given entries carried a hash for any algorithm MHL v1
    /// records (`xxh64`/`md5`/`sha1`) — there would be nothing to write.
    case noLegalHashes
}

/// Writes a single legacy MHL v1.0 file (https://mediahashlist.org) —
/// distinct from `MHLWriter`'s per-destination ASC-MHL v2 generation
/// chain — to one user-chosen location, for interop with tools that only
/// understand the older format.
///
/// V2-M4: element names/casing/root version confirmed against real MHL v1
/// files from the reference implementation's own test fixtures
/// (https://github.com/pomfort/mhl-tool `tests/aux_files/mhl_verify_*/*.mhl`,
/// e.g. `mhl_verify_xxhash64/xxhash64.mhl`), not the milestone's assumed
/// `version="1.1"` — every real fixture is `<hashlist version="1.0">`, so
/// that's what this writes. Confirmed shape: root `hashlist` (no XML
/// namespace — real files don't declare one) with a `creatorinfo` child
/// (`name`/`username`/`hostname`/`tool`/`startdate`/`finishdate`), then one
/// `hash` element per file *directly* under the root (no `hashes` wrapper,
/// unlike ASC-MHL v2) containing `file`/`size`/`lastmodificationdate` plus
/// whichever of `md5`/`sha1`/`xxhash64` that file has, then `hashdate`.
/// `xxh3_64`/`sha256`/`c4` have no v1 slot and are silently omitted per
/// entry — the real format only ever recorded those three algorithms.
public enum MHLLegacyWriter {
    /// MHL v1's element name for each algorithm it actually supports; `nil`
    /// for every algorithm v1 has no slot for.
    private static func v1ElementName(for algo: HashAlgorithm) -> String? {
        switch algo {
        case .xxh64: return "xxhash64"
        case .md5: return "md5"
        case .sha1: return "sha1"
        case .xxh3_64, .sha256, .c4: return nil
        }
    }

    /// Writes `entries` as a single MHL v1.0 file at `url`. Throws
    /// `.noLegalHashes` (writing nothing) if not one entry has any of the
    /// three v1-legal algorithms; an individual entry with none is simply
    /// skipped rather than failing the whole export.
    public static func write(to url: URL, entries: [MHLEntry], creator: MHLCreatorInfo) throws {
        let legalEntries = entries.compactMap { entry -> (MHLEntry, [(String, String)])? in
            let legalHashes = HashAlgorithm.mhlWriteOrder.compactMap { algo -> (String, String)? in
                guard let elementName = v1ElementName(for: algo), let value = entry.hashes[algo] else { return nil }
                return (elementName, value)
            }
            return legalHashes.isEmpty ? nil : (entry, legalHashes)
        }
        guard !legalEntries.isEmpty else { throw MHLLegacyWriterError.noLegalHashes }

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(identifier: "UTC")
        dateFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"

        let root = XMLElement(name: "hashlist")
        root.addAttribute(XMLNode.attribute(withName: "version", stringValue: "1.0") as! XMLNode)

        let creatorInfoElement = XMLElement(name: "creatorinfo")
        creatorInfoElement.addChild(XMLElement(name: "name", stringValue: creator.toolName))
        // V2-M5: prefer `AppSettings.operatorName` (via `creator.operatorName`)
        // once the user has set one; falls back to the OS account name exactly
        // as before when they haven't.
        let username = (creator.operatorName?.isEmpty == false) ? creator.operatorName! : ProcessInfo.processInfo.userName
        creatorInfoElement.addChild(XMLElement(name: "username", stringValue: username))
        creatorInfoElement.addChild(XMLElement(name: "hostname", stringValue: creator.hostname))
        creatorInfoElement.addChild(XMLElement(name: "tool", stringValue: "\(creator.toolName) v\(creator.toolVersion)"))
        creatorInfoElement.addChild(XMLElement(name: "startdate", stringValue: dateFormatter.string(from: creator.creationDate)))
        creatorInfoElement.addChild(XMLElement(name: "finishdate", stringValue: dateFormatter.string(from: creator.creationDate)))
        root.addChild(creatorInfoElement)

        for (entry, legalHashes) in legalEntries.sorted(by: { $0.0.relativePath < $1.0.relativePath }) {
            let hashElement = XMLElement(name: "hash")
            hashElement.addChild(XMLElement(name: "file", stringValue: entry.relativePath))
            hashElement.addChild(XMLElement(name: "size", stringValue: String(entry.sizeBytes)))
            hashElement.addChild(
                XMLElement(name: "lastmodificationdate", stringValue: dateFormatter.string(from: entry.hashDate))
            )
            for (elementName, value) in legalHashes {
                hashElement.addChild(XMLElement(name: elementName, stringValue: value))
            }
            hashElement.addChild(XMLElement(name: "hashdate", stringValue: dateFormatter.string(from: entry.hashDate)))
            root.addChild(hashElement)
        }

        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        try document.xmlData(options: .nodePrettyPrint).write(to: url, options: .atomic)
    }
}
