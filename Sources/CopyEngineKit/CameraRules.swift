/// One rule per camera format. A new camera is a new rule here and nothing else.
enum CameraRules {
    typealias Files = Set<SourcePath>
    typealias Claimed = (groups: [ClipGroup], cardFiles: Files)

    struct Rule {
        let format: GroupRule
        let isFound: (SourcePath) -> Bool
        let claim: (Files) -> Claimed
    }

    static let all = [
        Rule(format: .red, isFound: { isRDC($0) && $0.ext == "r3d" }, claim: red),
        Rule(format: .sonyXAVC, isFound: { $0.isUnder("private/m4root") }, claim: sonyXAVC),
        Rule(format: .sonyXOCN, isFound: { $0.isUnder("xdroot") }) { files in
            (perFile(files, .sonyXOCN, sidecars: ["xml"]) { $0.isUnder("xdroot") && $0.ext == "mxf" }, [])
        },
        Rule(format: .canon, isFound: { $0.ext == "crm" || $0.isUnder("contents/clips001") }, claim: canon),
        Rule(format: .braw, isFound: { $0.ext == "braw" }) { files in
            (perFile(files, .braw, sidecars: ["sidecar"]) { $0.ext == "braw" }, [])
        },
        Rule(format: .arri, isFound: { arriExtensions.contains($0.ext) }, claim: arri),
    ]

    /// Camera originals wherever they are, even outside their card's folders.
    static let extensions: Set<String> = ["r3d", "braw", "crm", "ari", "arx"]
    private static let arriExtensions: Set<String> = ["ari", "arx"]

    private static func isRDC(_ file: SourcePath) -> Bool {
        file.folder.lowercased().hasSuffix(".rdc")
    }

    /// One clip per `.RDC` folder: the `.R3D` parts, everything else in it a sidecar.
    private static func red(_ files: Files) -> Claimed {
        let folders = Dictionary(grouping: files.filter(isRDC), by: \.folder)
        let groups = folders.sorted { $0.key < $1.key }.compactMap { folder, files -> ClipGroup? in
            guard files.contains(where: { $0.ext == "r3d" }) else { return nil }
            let members = files.sorted { $0.path < $1.path }.map {
                ClipGroup.Member(path: $0.path, role: $0.ext == "r3d" ? .essence : .sidecar)
            }
            return ClipGroup(name: SourcePath(folder).stem, rule: .red, members: members)
        }
        return (groups, [])
    }

    private static func sonyXAVC(_ files: Files) -> Claimed {
        let groups = perFile(files, .sonyXAVC, sidecars: ["xml"]) {
            $0.isUnder("private/m4root/clip") && $0.ext == "mp4"
        }
        let folders = ["thmbnl", "sub", "general"].map { "private/m4root/\($0)" }
        let cardFiles = files.filter { file in
            folders.contains(where: file.isUnder)
                || file.isUnder("private/m4root")
                && ["mediapro.xml", "status.bin"].contains(file.name.lowercased())
        }
        return (groups, cardFiles)
    }

    /// One clip per `.CRM`, or per MXF on an XF-AVC card.
    private static func canon(_ files: Files) -> Claimed {
        let groups = perFile(files, .canon, sidecars: ["xml", "cpf"]) {
            $0.ext == "crm" || $0.isUnder("contents/clips001") && $0.ext == "mxf"
        }
        let claimed = Set(groups.flatMap(\.members).map(\.path))
        let cards = Set(files.compactMap(WholeFolders.card)).filter { $0.lowercased().hasSuffix("contents") }
        return (groups, files.filter { !claimed.contains($0.path) && WholeFolders.isInside(cards, $0) })
    }

    /// One clip per ARRIRAW sequence, with the other files of its folder.
    private static func arri(_ files: Files) -> Claimed {
        var groups = ImageSequences.find(in: files, extensions: arriExtensions, rule: .arri)
        let byFolder = Dictionary(grouping: groups.indices) { SourcePath.parent(of: groups[$0].members[0].path) }
        let claimed = Set(groups.flatMap(\.members).map(\.path))
        for file in files.sorted(by: { $0.path < $1.path }) where !claimed.contains(file.path) {
            var owners = byFolder[file.folder] ?? []
            // Several clips in one folder: it goes with the one it is named after.
            if owners.count > 1 { owners = owners.filter { file.name.hasPrefix(groups[$0].name) } }
            if owners.count == 1 { groups[owners[0]].members.append(.init(path: file.path, role: .sidecar)) }
        }
        return (groups, [])
    }

    /// One clip per matching file, with the sidecars beside it: same name, or Sony's `…M01`.
    private static func perFile(
        _ files: Files, _ rule: GroupRule, sidecars: Set<String>, where isClip: (SourcePath) -> Bool
    ) -> [ClipGroup] {
        func key(_ file: SourcePath) -> String { "\(file.folder)/\(file.stem)".lowercased() }
        let beside = Dictionary(grouping: files.filter { sidecars.contains($0.ext) }, by: key)
        return files.filter(isClip).sorted { $0.path < $1.path }.map { clip in
            let found = (beside[key(clip)] ?? []) + (beside[key(clip) + "m01"] ?? [])
            let members = found.sorted { $0.path < $1.path }.map { ClipGroup.Member(path: $0.path, role: .sidecar) }
            return ClipGroup(name: clip.stem, rule: rule, members: [.init(path: clip.path, role: .essence)] + members)
        }
    }
}
