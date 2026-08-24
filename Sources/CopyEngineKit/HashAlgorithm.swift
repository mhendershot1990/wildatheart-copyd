import Foundation

/// A hashing algorithm `HashKit` can compute over a file's bytes.
///
/// `xxh64` is the always-on primary hash used everywhere else in the engine
/// (`file.xxh64`, `copyTask.sourceXXH64`, `fileInstance.xxh64`) — its
/// semantics are untouched by V2-M3. The other cases are additive: a job may
/// opt into computing any subset of them alongside `xxh64`, persisted as
/// extra `fileHash` rows and `extraHashes` JSON blobs.
///
/// Raw values double as the on-disk CSV tokens for `copyJob.hashAlgos` and
/// the JSON keys for `extraHashes` — keep them exactly as specified.
public enum HashAlgorithm: String, CaseIterable, Codable, Sendable {
    case xxh64
    case xxh3_64
    case md5
    case sha1
    case sha256
    case c4

    /// Short UI label — used by `NewOffloadSheet`'s hash-algorithm checkboxes.
    public var displayName: String {
        switch self {
        case .xxh64: return "xxh64"
        case .xxh3_64: return "xxh3"
        case .md5: return "MD5"
        case .sha1: return "SHA-1"
        case .sha256: return "SHA-256"
        case .c4: return "C4"
        }
    }

    /// V2-M4: the ASC-MHL v2.0 generation-file element name for this
    /// algorithm. Confirmed against the real schema
    /// (https://github.com/ascmitc/mhl `xsd/ASCMHL.xsd`'s `HashType`
    /// hash-format choice: `c4`, `md5`, `sha1`, `xxh128`, `xxh3`, `xxh64`) —
    /// `xxh3_64` maps to the shorter `xxh3` element name, not
    /// `xxh3_64`/`xxh3-64`. `sha256` has NO element in the real v2.0 schema
    /// (only `xxh128`, which this app doesn't compute, sits alongside it);
    /// it's still given an explicit `<sha256>` element here as a deliberate,
    /// non-conformant extension so a job that computed it doesn't silently
    /// drop it from the manifest — noted as a deviation from the spec.
    var mhlElementName: String {
        switch self {
        case .xxh64: return "xxh64"
        case .xxh3_64: return "xxh3"
        case .md5: return "md5"
        case .sha1: return "sha1"
        case .sha256: return "sha256"
        case .c4: return "c4"
        }
    }

    /// Reverses `mhlElementName`, for `MHLReader` parsing either our own
    /// output or stock ascmhl-tool output. `nil` for any element name this
    /// app doesn't recognize (e.g. `xxh128`, which nothing here computes).
    static func forMHLElementName(_ elementName: String) -> HashAlgorithm? {
        allCases.first { $0.mhlElementName == elementName }
    }

    /// Write order for hash-format elements inside a `<hash>`/`<file>` entry:
    /// the real schema's fixed sequence (`c4`, `md5`, `sha1`, `xxh3`, `xxh64`
    /// — `xxh128` omitted, this app never computes it), with the
    /// non-conformant `sha256` extension appended last so the spec-legal
    /// elements always come first.
    static let mhlWriteOrder: [HashAlgorithm] = [.c4, .md5, .sha1, .xxh3_64, .xxh64, .sha256]
}
