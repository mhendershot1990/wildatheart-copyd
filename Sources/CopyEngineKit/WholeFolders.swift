/// Folders that must stay in one piece: camera cards and Mac packages.
enum WholeFolders {
    /// Folders that define a camera card. The first one is the top of the card.
    private static let cardLayouts = [["private", "m4root"], ["xdroot"], ["contents", "clips001"]]
    private static let redCard = ".rdm"
    /// Folders macOS shows as a single file; taken apart, they no longer open.
    private static let packages = [
        ".fcpbundle", ".dra", ".imovielibrary", ".photoslibrary", ".logicx", ".band", ".app",
        ".bundle", ".rtfd",
    ]

    /// The outermost Mac package it is in.
    static func package(of file: SourcePath) -> String? {
        top(of: file) { folders, index in packages.contains { folders[index].hasSuffix($0) } }
    }

    /// The top folder of the camera card it is in, e.g. `CamA/PRIVATE`.
    static func card(of file: SourcePath) -> String? {
        top(of: file) { folders, index in
            folders[index].hasSuffix(redCard)
                || cardLayouts.contains { folders[index...].starts(with: $0) }
        }
    }

    /// Is it in one of the cards found, at any depth?
    static func isInside(_ cards: Set<String>, _ file: SourcePath) -> Bool {
        var folder = file.folder
        while !folder.isEmpty {
            if cards.contains(folder) { return true }
            folder = SourcePath.parent(of: folder)
        }
        return false
    }

    private static func top(of file: SourcePath, where matches: ([String], Int) -> Bool) -> String? {
        let folders = file.folders
        let lowered = folders.map { $0.lowercased() }
        guard let index = lowered.indices.first(where: { matches(lowered, $0) }) else { return nil }
        return folders[...index].joined(separator: "/")
    }
}
