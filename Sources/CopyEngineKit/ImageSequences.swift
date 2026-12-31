/// Frame files that share a folder, a name and a frame-number width are one clip.
enum ImageSequences {
    private struct Key: Hashable {
        let folder: String
        let base: String
        let ext: String
        let width: Int
    }

    static func find(in files: Set<SourcePath>, extensions: Set<String>, rule: GroupRule) -> [ClipGroup] {
        var frames: [Key: [(digits: String, path: String)]] = [:]
        for file in files where extensions.contains(file.ext) {
            guard let (base, digits) = ClipDetector.splitFrame(file.stem) else { continue }
            let key = Key(folder: file.folder, base: base, ext: file.ext, width: digits.count)
            frames[key, default: []].append((digits, file.path))
        }
        return frames.filter { $0.value.count >= ClipDetector.minimumSequenceFrameCount }.map { key, found in
            // Same width, so sorting the text sorts the numbers.
            let members = found.sorted { $0 < $1 }.map { ClipGroup.Member(path: $0.path, role: .essence) }
            return ClipGroup(name: ClipDetector.displayName(base: key.base), rule: rule, members: members)
        }
        .sorted { $0.members[0].path < $1.members[0].path }
    }
}
