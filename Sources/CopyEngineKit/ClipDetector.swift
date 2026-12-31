import Foundation
import LibraryKit

/// A clip candidate discovered by `ClipDetector.detect(files:)`, before its
/// `clip` row (and its members' `file.clipId`) have been written to the
/// library. `CopyEngine.createJob` consumes these in the same transaction it
/// writes `file` rows in.
public struct DetectedClip: Sendable, Equatable {
    public let name: String
    public let clipType: ClipType
    public let directoryPath: String
    public let ext: String
    public let frameCount: Int
    public let firstFrame: Int?
    public let lastFrame: Int?
    public let totalBytes: Int64

    /// The clip's member files' relative paths. For `.imageSequence` these
    /// are sorted ascending by frame number (not by path) — `CopyEngine`
    /// relies on that order to pick the middle frame for thumbnailing. For
    /// `.redClip` they're sorted by relative path, which is the only
    /// deterministic order a `.R3D` chunk's name offers.
    public let memberRelativePaths: [String]

    public init(
        name: String,
        clipType: ClipType,
        directoryPath: String,
        ext: String,
        frameCount: Int,
        firstFrame: Int?,
        lastFrame: Int?,
        totalBytes: Int64,
        memberRelativePaths: [String]
    ) {
        self.name = name
        self.clipType = clipType
        self.directoryPath = directoryPath
        self.ext = ext
        self.frameCount = frameCount
        self.firstFrame = firstFrame
        self.lastFrame = lastFrame
        self.totalBytes = totalBytes
        self.memberRelativePaths = memberRelativePaths
    }
}

/// Groups a scan's flat file list into RED (`.RDC` folder) and image-sequence
/// clips. Pure and synchronous — `CopyEngine.createJob` calls this right
/// after `FileScanner.scan` and writes the result inside the same transaction
/// as the `file` rows it groups.
///
/// A file matched by either rule is "claimed" and cannot also join the other
/// kind of clip; every unclaimed file simply gets `clipId == nil` (a loose
/// file) — `CopyEngine` never has to ask which rule ran, only whether a given
/// relative path shows up in some `DetectedClip.memberRelativePaths`.
public enum ClipDetector {
    /// Minimum same-base/ext/digit-width files in one directory to call it an
    /// image sequence, per the milestone spec. Below this, files are left
    /// loose (`clipId == nil`) rather than becoming a degenerate 1- or 2-frame
    /// "clip".
    static let minimumSequenceFrameCount = 3

    // The patterns and rules below mirror the wildatheart server's
    // `clip_grouping/sequences.py` exactly (DOTTED, ANY_SEPARATOR,
    // RANGE_TOKEN, the `frame` file-type list, MIN_FRAMES). The metadata records
    // wah-copyd uploads (first frame + `sequence`) are matched to the
    // server's clips, so any difference here shows up as failed metadata.
    // `[0-9]` rather than `\d`: `\d` also matches non-ASCII digits.

    /// Matches `<base>[._]<digits>` against a filename's stem (extension
    /// already stripped by the caller). The trailing `$` anchors the digit
    /// run to the very end of the stem, so there's exactly one valid split
    /// for any given stem — no backtracking ambiguity to worry about.
    private static let sequenceStemPattern: NSRegularExpression = {
        // A hand-verified literal pattern; failing to compile would be a
        // programmer error, not a runtime condition.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "^(.+)[._]([0-9]+)$")
    }()

    /// Looser split, tried when `sequenceStemPattern` doesn't match: any
    /// non-digit character may precede the trailing frame number, e.g. a
    /// render's `C003C002_250110_R25P.[1183404-1183918]01183405.exr` (`]`
    /// before the digits). The separator stays part of the grouping base.
    private static let frameStemPattern: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "^(.*[^0-9])([0-9]+)$")
    }()

    /// A `.[first-last]` (or `_[first-last]`) frame-range token at the end of
    /// a base, stripped from the clip's display name.
    private static let rangeTokenPattern: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "[._ -]?\\[[0-9]+-[0-9]+\\]$")
    }()

    /// Extensions of single-frame image formats that come in sequences. Only
    /// these ever form a sequence: for video, audio or camera stills
    /// (`C0001.MP4`, `take_001.WAV`, `DSC_0001.JPG`) a trailing number is a
    /// clip or photo counter, not a frame number, so each file stays its own
    /// clip.
    ///
    /// This is only the default: the server's list is editable (admin File
    /// types page), so the launcher fetches it and passes it per job
    /// (`scan`/`startJob` `frameExtensions`). The default matches the
    /// server's seeded list, for clients that don't send one.
    public static let defaultFrameExtensions: Set<String> = [
        "exr", "dpx", "cin", "ari", "arx", "dng", "tif", "tiff", "png", "tga",
    ]

    /// A client-supplied extension list as `detect` compares it: lowercase,
    /// without a leading dot, blanks dropped.
    public static func normalizedExtensions(_ raw: [String]) -> Set<String> {
        Set(raw.compactMap { entry in
            var ext = entry.trimmingCharacters(in: .whitespaces).lowercased()
            while ext.hasPrefix(".") { ext.removeFirst() }
            return ext.isEmpty ? nil : ext
        })
    }

    /// Groups `files` (one directory's worth, or more) into clips. Only
    /// `frameExtensions` (lowercase, no dot) can form image sequences.
    public static func detect(
        files: [ScannedFile], frameExtensions: Set<String> = defaultFrameExtensions
    ) -> [DetectedClip] {
        var claimed = Set<String>()
        var clips: [DetectedClip] = []
        clips.append(contentsOf: detectRedClips(files: files, claimed: &claimed))
        clips.append(contentsOf: detectImageSequences(files: files, frameExtensions: frameExtensions, claimed: &claimed))
        return clips
    }

    // MARK: - RED (`.RDC` folders)

    /// One clip per directory whose name ends in `.RDC` (case-insensitive —
    /// simplest-correct choice: RED's own tooling always writes it uppercase,
    /// but matching case-insensitively costs nothing and is more forgiving of
    /// a renamed/lowercased folder) and that contains at least one `.R3D`
    /// file directly inside it. Non-`.R3D` files in that same folder (e.g. a
    /// sidecar `.RMD`) are left loose — only the `.R3D` parts join the clip.
    private static func detectRedClips(files: [ScannedFile], claimed: inout Set<String>) -> [DetectedClip] {
        var r3dFilesByDirectory: [String: [ScannedFile]] = [:]
        for file in files where file.ext.lowercased() == "r3d" {
            r3dFilesByDirectory[directoryPath(of: file.relativePath), default: []].append(file)
        }

        var clips: [DetectedClip] = []
        for directory in r3dFilesByDirectory.keys.sorted() {
            guard let dirName = lastPathComponent(of: directory), dirName.lowercased().hasSuffix(".rdc") else {
                continue
            }
            let members = r3dFilesByDirectory[directory]!.sorted { $0.relativePath < $1.relativePath }
            let totalBytes = members.reduce(Int64(0)) { $0 + $1.sizeBytes }
            clips.append(
                DetectedClip(
                    name: String(dirName.dropLast(4)), // strip the 4-char ".RDC"/".rdc" suffix
                    clipType: .redClip,
                    directoryPath: directory,
                    ext: "r3d",
                    frameCount: members.count,
                    firstFrame: nil,
                    lastFrame: nil,
                    totalBytes: totalBytes,
                    memberRelativePaths: members.map(\.relativePath)
                )
            )
            for member in members { claimed.insert(member.relativePath) }
        }
        return clips
    }

    // MARK: - Image sequences

    private struct SequenceKey: Hashable {
        let directoryPath: String
        let base: String
        let ext: String
        let digitWidth: Int
    }

    private struct SequenceMember {
        let relativePath: String
        let sizeBytes: Int64
        let frame: Int
    }

    /// Within one directory, groups files sharing the same base name,
    /// extension, and zero-padded digit width into one clip apiece — frame
    /// contiguity is explicitly NOT required (a dropped/missing frame still
    /// yields one clip spanning `firstFrame...lastFrame` with `frameCount`
    /// less than that range's span).
    private static func detectImageSequences(
        files: [ScannedFile], frameExtensions: Set<String>, claimed: inout Set<String>
    ) -> [DetectedClip] {
        var groups: [SequenceKey: [SequenceMember]] = [:]
        var groupOrder: [SequenceKey] = []

        for file in files {
            guard !claimed.contains(file.relativePath), !file.ext.isEmpty else { continue }
            // AppleDouble `._name.0001.exr` files are system clutter (the
            // server's `is_system`), never frames.
            guard !file.fileName.hasPrefix("._") else { continue }
            guard let (base, digits) = parseSequenceStem(
                fileName: file.fileName, ext: file.ext, frameExtensions: frameExtensions
            ) else { continue }
            guard let frame = Int(digits) else { continue }
            let key = SequenceKey(
                directoryPath: directoryPath(of: file.relativePath),
                base: base,
                ext: file.ext.lowercased(),
                digitWidth: digits.count
            )
            if groups[key] == nil { groupOrder.append(key) }
            groups[key, default: []].append(
                SequenceMember(relativePath: file.relativePath, sizeBytes: file.sizeBytes, frame: frame)
            )
        }

        var clips: [DetectedClip] = []
        for key in groupOrder {
            guard let members = groups[key], members.count >= minimumSequenceFrameCount else { continue }
            let sortedMembers = members.sorted { ($0.frame, $0.relativePath) < ($1.frame, $1.relativePath) }
            let totalBytes = sortedMembers.reduce(Int64(0)) { $0 + $1.sizeBytes }
            clips.append(
                DetectedClip(
                    name: displayName(base: key.base),
                    clipType: .imageSequence,
                    directoryPath: key.directoryPath,
                    ext: key.ext,
                    frameCount: sortedMembers.count,
                    firstFrame: sortedMembers.first?.frame,
                    lastFrame: sortedMembers.last?.frame,
                    totalBytes: totalBytes,
                    memberRelativePaths: sortedMembers.map(\.relativePath)
                )
            )
            for member in sortedMembers { claimed.insert(member.relativePath) }
        }
        return clips
    }

    /// Splits a frame file's extension-less stem into `(base, digits)`: the
    /// `<base>.<digits>` / `<base>_<digits>` pattern first, else any non-digit
    /// character before the trailing digit run. `nil` for anything that isn't
    /// a frame format (in `frameExtensions`) or has no such split.
    private static func parseSequenceStem(
        fileName: String, ext: String, frameExtensions: Set<String>
    ) -> (base: String, digits: String)? {
        guard frameExtensions.contains(ext.lowercased()), fileName.count > ext.count + 1 else { return nil }
        let stem = String(fileName.dropLast(ext.count + 1))
        return splitFrame(stem)
    }

    static func splitFrame(_ stem: String) -> (base: String, digits: String)? {
        split(stem, sequenceStemPattern) ?? split(stem, frameStemPattern)
    }

    private static func split(_ stem: String, _ pattern: NSRegularExpression) -> (base: String, digits: String)? {
        let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
        guard let match = pattern.firstMatch(in: stem, range: range),
              let baseRange = Range(match.range(at: 1), in: stem),
              let digitsRange = Range(match.range(at: 2), in: stem) else {
            return nil
        }
        return (String(stem[baseRange]), String(stem[digitsRange]))
    }

    /// The clip name for a grouping base: drops a trailing frame-range token
    /// (`NAME.[1183404-1183918]` → `NAME`) and a trailing
    /// separator (`shot-` → `shot`). Falls back to the base itself.
    static func displayName(base: String) -> String {
        let range = NSRange(base.startIndex..<base.endIndex, in: base)
        let stripped = rangeTokenPattern.stringByReplacingMatches(in: base, range: range, withTemplate: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        return stripped.isEmpty ? base : stripped
    }

    // MARK: - Shared path helpers

    /// The directory portion of a `/`-joined relative path (`FileScanner`'s
    /// convention), or `""` for a file directly at the asset's root.
    private static func directoryPath(of relativePath: String) -> String {
        guard let slashIndex = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<slashIndex])
    }

    /// The last component of a `/`-joined relative directory path, or `nil`
    /// for the root (`""`).
    private static func lastPathComponent(of directoryPath: String) -> String? {
        guard !directoryPath.isEmpty else { return nil }
        guard let slashIndex = directoryPath.lastIndex(of: "/") else { return directoryPath }
        return String(directoryPath[directoryPath.index(after: slashIndex)...])
    }
}
