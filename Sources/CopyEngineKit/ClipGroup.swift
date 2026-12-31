/// What a file is to the clip it belongs to.
public enum FileRole: String, Sendable {
    case essence, audio, still, sidecar, other
}

/// How a group was recognised: a camera format, or what was left over.
public enum GroupRule: String, Sendable {
    case red
    case sonyXAVC = "sony_xavc"
    case sonyXOCN = "sony_xocn"
    case canon, braw, arri
    /// An image sequence that isn't ARRIRAW.
    case sequence
    /// Any other video, audio or still file.
    case generic
    /// A folder macOS shows as one file, e.g. a Final Cut library.
    case package
    /// A document or anything else: not a clip.
    case file
}

/// One clip with its sidecars, or a single file or package.
public struct ClipGroup: Sendable {
    public struct Member: Sendable, Hashable {
        public let path: String
        public let role: FileRole
    }

    public internal(set) var name: String
    public let rule: GroupRule
    public internal(set) var members: [Member]
}

/// Every file of a source: in one group, or loose.
public struct Grouping: Sendable {
    /// The camera formats found.
    public let formats: [GroupRule]
    public let groups: [ClipGroup]
    /// The card's own index files and thumbnails. They describe the card, not one clip.
    public let cardFiles: [String]
    /// Finder and Windows leftovers, never worth copying.
    public let clutter: [String]
}
