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
}
