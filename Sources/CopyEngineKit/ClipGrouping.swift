/// Sorts a source's files into clips with their sidecars. A source can hold several camera
/// formats: each rule takes its own files, and what none of them takes is sorted by file type.
public enum ClipGrouping {
    private static let video: Set<String> = ["mov", "mp4", "m4v", "mxf", "mts", "m2ts", "avi"]
    private static let audio: Set<String> = ["wav", "bwf", "mp3", "m4a", "aif", "aiff", "flac"]
    private static let still: Set<String> = [
        "jpg", "jpeg", "png", "tif", "tiff", "dng", "heic", "cr3", "arw", "nef", "exr", "dpx",
    ]
    private static let clutterFiles: Set<String> = [".ds_store", "thumbs.db"]
    private static let clutterFolders: Set<String> = [
        ".spotlight-v100", ".trashes", ".fseventsd", ".temporaryitems",
    ]

    public static func group(_ paths: [String]) -> Grouping {
        let files = Set(paths.map(SourcePath.init))
        let clutter = files.filter(isClutter)
        var left = files.subtracting(clutter)
        var groups = packages(in: left)
        take(groups, from: &left)

        let rules = CameraRules.all.filter { left.contains(where: $0.isFound) }
        let cards = Set(left.compactMap(WholeFolders.card))
        var cardFiles: Set<SourcePath> = []
        for rule in rules {
            let claimed = rule.claim(left)
            groups += claimed.groups
            take(claimed.groups, from: &left)
            cardFiles.formUnion(claimed.cardFiles)
            left.subtract(claimed.cardFiles)
        }
        let index = left.filter { WholeFolders.isInside(cards, $0) && !isMedia($0) }
        cardFiles.formUnion(index)
        left.subtract(index)

        let sequences = ImageSequences.find(in: left, extensions: ClipDetector.defaultFrameExtensions, rule: .sequence)
        take(sequences, from: &left)
        groups += sequences + left.sorted { $0.path < $1.path }.map(single)
        makeNamesUnique(&groups)
        return Grouping(
            formats: rules.map(\.format), groups: groups,
            cardFiles: cardFiles.map(\.path).sorted(), clutter: clutter.map(\.path).sorted()
        )
    }

    private static func take(_ groups: [ClipGroup], from left: inout Set<SourcePath>) {
        for member in groups.lazy.flatMap(\.members) { left.remove(SourcePath(member.path)) }
    }

    private static func isClutter(_ file: SourcePath) -> Bool {
        clutterFiles.contains(file.name.lowercased()) || file.name.hasPrefix("._")
            || file.folders.contains { clutterFolders.contains($0.lowercased()) }
    }

    private static func isMedia(_ file: SourcePath) -> Bool {
        video.contains(file.ext) || audio.contains(file.ext) || CameraRules.extensions.contains(file.ext)
    }

    private static func packages(in files: Set<SourcePath>) -> [ClipGroup] {
        var found: [String: [String]] = [:]
        for file in files {
            if let top = WholeFolders.package(of: file) { found[top, default: []].append(file.path) }
        }
        return found.sorted { $0.key < $1.key }.map { top, paths in
            let members = paths.sorted().map { ClipGroup.Member(path: $0, role: .other) }
            return ClipGroup(name: SourcePath(top).name, rule: .package, members: members)
        }
    }

    private static func single(_ file: SourcePath) -> ClipGroup {
        let role: FileRole
        if video.contains(file.ext) || CameraRules.extensions.contains(file.ext) {
            role = .essence
        } else if audio.contains(file.ext) {
            role = .audio
        } else if still.contains(file.ext) {
            role = .still
        } else {
            return ClipGroup(name: file.name, rule: .file, members: [.init(path: file.path, role: .other)])
        }
        return ClipGroup(name: file.stem, rule: .generic, members: [.init(path: file.path, role: role)])
    }

    /// A name used twice becomes the path without its extension, and with it if that is
    /// used twice too (`IMG_1.jpg` next to `IMG_1.mov`).
    private static func makeNamesUnique(_ groups: inout [ClipGroup]) {
        let withoutExtension = { (path: String) in path.lastIndex(of: ".").map { String(path[..<$0]) } ?? path }
        for rename in [withoutExtension, { $0 }] {
            let used = Dictionary(groups.map { ($0.name, 1) }, uniquingKeysWith: +)
            for index in groups.indices where used[groups[index].name, default: 0] > 1 {
                let first = SourcePath(groups[index].members[0].path)
                groups[index].name = rename(WholeFolders.package(of: first) ?? first.path)
            }
        }
    }
}
