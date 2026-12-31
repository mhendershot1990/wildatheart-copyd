/// A file's path in a source, taken apart once: the rules look at the parts many times.
struct SourcePath: Hashable {
    let path: String
    let folder: String
    let name: String
    let stem: String
    /// Lowercase, without the dot.
    let ext: String
    let lowered: String

    init(_ path: String) {
        self.path = path
        folder = Self.parent(of: path)
        name = path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
        if let dot = name.lastIndex(of: "."), name[..<dot].contains(where: { $0 != "." }) {
            stem = String(name[..<dot])
            ext = name[name.index(after: dot)...].lowercased()
        } else {
            stem = name
            ext = ""
        }
        lowered = path.lowercased()
    }

    static func == (left: Self, right: Self) -> Bool { left.path == right.path }
    func hash(into hasher: inout Hasher) { hasher.combine(path) }

    /// Is it somewhere inside `folders`, e.g. `private/m4root`?
    func isUnder(_ folders: String) -> Bool {
        lowered.hasPrefix("\(folders)/") || lowered.contains("/\(folders)/")
    }

    /// The names of the folders it is in, outermost first.
    var folders: [Substring] { folder.split(separator: "/") }

    /// `a/b/c.mov` → `a/b`; "" at the top.
    static func parent(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }
}
