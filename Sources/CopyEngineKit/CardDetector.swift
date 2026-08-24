import Foundation
import LibraryKit

/// Result of `CardDetector.detect(root:)` — spelled as a labeled tuple per
/// the milestone spec rather than a nominal type, since callers only ever
/// destructure it.
public typealias CardDetection = (vendor: CameraVendor?, reelName: String?, isCameraCard: Bool)

/// Recognizes a mounted camera card's vendor/layout from a shallow scan of
/// its root, and makes a best-effort guess at its reel/roll name.
///
/// Pure and synchronous, like `ClipDetector` — `CopyEngine.createJob` calls
/// this once per job, right alongside `ClipDetector.detect(files:)`, and
/// only reads the filesystem (never the already-scanned `[ScannedFile]`
/// list) since it needs directory *names*, including ones `FileScanner`
/// itself may not descend into for a plain, non-card folder.
///
/// Deliberately shallow: real card layouts put their (potentially tens of
/// thousands of) actual media files one level below the directory whose
/// *name* is diagnostic (an ARRI clip folder, a RED `.RDC` folder, DJI's
/// `100MEDIA`, ...), so `detect` never needs to open one of those to
/// confirm a match — it only needs to see the name, which its parent
/// directory's listing already provides for free. Capping the walk at
/// `maxScanDepth` (4) is what keeps this "enumerate at most a few directory
/// levels" rather than a full deep walk: every rule below needs at most 4
/// levels, and — critically — the walk never recurses *into* a directory
/// found at exactly that depth, so a 56k-frame ARRIRAW clip folder sitting
/// at depth 4 is named but never listed.
public enum CardDetector {
    /// Deepest directory level the shared shallow scan descends to (root's
    /// direct children are level 1). Covers every rule below (RED ≤3, ARRI
    /// ≤4, Sony's nested `PRIVATE/M4ROOT/CLIP` ≤3, BMD ≤2, DJI ≤3) without
    /// ever needing to look inside a matched leaf directory.
    private static let maxScanDepth = 4

    private static let arriClipNamePattern = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: "^[A-Z]\\d{3}C\\d{3}_\\d{6}_?[A-Z0-9]*$"
    )
    private static let arriReelFolderPattern = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: "^[A-Z]\\d{3}[A-Z0-9]+$"
    )
    private static let redReelPrefixPattern = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: "^[A-Z]\\d{3}$"
    )
    private static let djiFilePattern = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: "DJI_\\d{4}"
    )

    // MARK: - Entry point

    public static func detect(root: URL) -> CardDetection {
        let entries = shallowScan(root: root, maxDepth: maxScanDepth)
        let rootName = root.lastPathComponent

        // Priority order per the milestone spec: RED, ARRI, Sony, BMD, DJI —
        // structured markers beat loose file matches.
        if let reel = detectRed(entries: entries) { return (.red, reel, true) }
        if let reel = detectArri(entries: entries) { return (.arri, reel, true) }
        if detectSony(entries: entries) { return (.sony, rootName, true) }
        if detectBlackmagic(entries: entries) { return (.blackmagic, rootName, true) }
        if detectDJI(entries: entries) { return (.dji, rootName, true) }
        return (nil, nil, false)
    }

    // MARK: - RED

    /// Returns the derived reel (possibly `nil`) if a RED marker was found,
    /// or `nil` (the whole optional, not just the reel) if RED wasn't
    /// detected at all — distinguished by the caller only via `if let`, so a
    /// detected-but-reel-unknown RED card would need a different shape; RED's
    /// reel derivation only fails to produce a name when the `.RDC` prefix
    /// doesn't match the expected pattern, which is rare enough that
    /// treating "found but no reel" the same as "not found" isn't a
    /// meaningful case here — kept simple per the milestone's "simplest
    /// option on ambiguity" guidance.
    private static func detectRed(entries: [Entry]) -> String?? {
        let rdcDirs = entries
            .filter { $0.isDirectory && $0.depth <= 3 && $0.name.lowercased().hasSuffix(".rdc") }
            .sorted { $0.relativePath < $1.relativePath }
        let magazineFiles = entries.contains {
            !$0.isDirectory && $0.depth == 1 &&
                ["digital_magazine.bin", "digital_magdynamic.bin"].contains($0.name.lowercased())
        }
        guard !rdcDirs.isEmpty || magazineFiles else { return nil }
        guard let first = rdcDirs.first else { return .some(nil) }
        return .some(redReel(rdcDirectoryName: first.name))
    }

    /// RED reel: the `.RDC` folder's name up to (not including) its first
    /// `_`, if that prefix matches `^[A-Z]\d{3}$` (e.g. `A001_C001_0110XX.RDC`
    /// → `"A001"`); `nil` otherwise.
    static func redReel(rdcDirectoryName: String) -> String? {
        let withoutSuffix = rdcDirectoryName.lowercased().hasSuffix(".rdc")
            ? String(rdcDirectoryName.dropLast(4))
            : rdcDirectoryName
        guard let underscoreIndex = withoutSuffix.firstIndex(of: "_") else { return nil }
        let prefix = String(withoutSuffix[..<underscoreIndex])
        return matches(redReelPrefixPattern: prefix) ? prefix : nil
    }

    // MARK: - ARRI

    private static func detectArri(entries: [Entry]) -> String?? {
        let clipNameEntries = entries
            .filter { $0.depth <= maxScanDepth && matches(arriClipNamePattern: $0.name) }
            .sorted { $0.relativePath < $1.relativePath }
        let arxAriFiles = entries.contains {
            !$0.isDirectory && $0.depth <= maxScanDepth && ["arx", "ari"].contains(($0.name as NSString).pathExtension.lowercased())
        }
        guard !clipNameEntries.isEmpty || arxAriFiles else { return nil }
        guard let first = clipNameEntries.first else { return .some(nil) }
        let enclosingFolderName = first.pathComponents.count >= 2 ? first.pathComponents[first.pathComponents.count - 2] : nil
        return .some(arriReel(clipName: first.name, enclosingFolderName: enclosingFolderName))
    }

    /// ARRI reel: the enclosing reel folder's name if it matches
    /// `^[A-Z]\d{3}[A-Z0-9]+$` (e.g. `C001R25P`); otherwise the clip name's
    /// trailing `_`-token (e.g. `R25P` from `C001C003_250110_R25P`); `nil`
    /// when neither yields anything.
    static func arriReel(clipName: String, enclosingFolderName: String?) -> String? {
        if let enclosingFolderName, matches(arriReelFolderPattern: enclosingFolderName) {
            return enclosingFolderName
        }
        guard let lastUnderscore = clipName.lastIndex(of: "_") else { return nil }
        let trailing = String(clipName[clipName.index(after: lastUnderscore)...])
        return trailing.isEmpty ? nil : trailing
    }

    // MARK: - Sony

    /// `XDROOT/Clip` or `PRIVATE/M4ROOT/CLIP`, anchored at/near the root
    /// (i.e. found as an exact nested path from the root within the shallow
    /// scan) rather than matched anywhere in a deep tree.
    private static func detectSony(entries: [Entry]) -> Bool {
        entries.contains { entry in
            guard entry.isDirectory else { return false }
            let lowered = entry.pathComponents.map { $0.lowercased() }
            return lowered == ["xdroot", "clip"] || lowered == ["private", "m4root", "clip"]
        }
    }

    // MARK: - Blackmagic

    private static func detectBlackmagic(entries: [Entry]) -> Bool {
        entries.contains { !$0.isDirectory && $0.depth <= 2 && $0.name.lowercased().hasSuffix(".braw") }
    }

    // MARK: - DJI

    private static func detectDJI(entries: [Entry]) -> Bool {
        let dcimDirs = entries.contains { entry in
            guard entry.isDirectory, entry.depth == 2, entry.pathComponents.count == 2 else { return false }
            guard entry.pathComponents[0].lowercased() == "dcim" else { return false }
            let name = entry.pathComponents[1].uppercased()
            return name.hasPrefix("DJI_") || name == "100MEDIA"
        }
        if dcimDirs { return true }
        return entries.contains { !$0.isDirectory && $0.depth <= 3 && matches(djiFilePattern: $0.name) }
    }

    // MARK: - Regex helpers

    private static func matches(redReelPrefixPattern text: String) -> Bool {
        fullMatch(redReelPrefixPattern, text)
    }

    private static func matches(arriClipNamePattern text: String) -> Bool {
        fullMatch(arriClipNamePattern, text)
    }

    private static func matches(arriReelFolderPattern text: String) -> Bool {
        fullMatch(arriReelFolderPattern, text)
    }

    private static func matches(djiFilePattern text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return djiFilePattern.firstMatch(in: text, range: range) != nil
    }

    private static func fullMatch(_ regex: NSRegularExpression, _ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return false }
        return match.range == range
    }

    // MARK: - Shallow scan

    /// One filesystem entry discovered by `shallowScan`, at or below `root`.
    private struct Entry {
        let pathComponents: [String]
        let isDirectory: Bool

        var depth: Int { pathComponents.count }
        var name: String { pathComponents.last ?? "" }
        var relativePath: String { pathComponents.joined(separator: "/") }
    }

    /// Lists `root`'s contents down to `maxDepth` directory levels
    /// (root's direct children are depth 1). Never recurses into a
    /// directory found *at* `maxDepth` — that's what keeps a card's actual
    /// (potentially huge) per-clip file listings out of this scan
    /// entirely. Nil-tolerant: an unreadable directory (permissions, or the
    /// volume having just vanished) simply contributes no entries rather
    /// than throwing.
    private static func shallowScan(root: URL, maxDepth: Int) -> [Entry] {
        var results: [Entry] = []
        func walk(_ dir: URL, relative: [String], depth: Int) {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { return }
            for item in items {
                let name = item.lastPathComponent
                let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let pathComponents = relative + [name]
                results.append(Entry(pathComponents: pathComponents, isDirectory: isDirectory))
                if isDirectory, depth < maxDepth {
                    walk(item, relative: pathComponents, depth: depth + 1)
                }
            }
        }
        walk(root, relative: [], depth: 1)
        return results
    }
}
