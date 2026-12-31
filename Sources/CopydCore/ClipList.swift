import CopyEngineKit
import Foundation

/// `group`: reads a scan's manifest and writes its files sorted into clips.
///
/// Clip list (`wah-clips/1`), one object per line:
/// 1. header `{"schema", "formats"}`
/// 2. per clip, package or single file `{"name", "rule", "files": [{"path", "size", "role"}]}`
/// 3. footer `{"cardFiles": [...], "clutter": [...]}`, each `{"path", "size"}`
public enum ClipList {
    public static func write(manifest: URL) throws -> JSONObject {
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            throw CopydError.notFound("manifest \(manifest.path)")
        }
        var sizes: [String: Int64] = [:]
        try NDJSONReader.forEachLine(of: manifest) { line in
            let object = try JSONLine.decode(line)
            guard let path = object["path"] as? String else { return }
            sizes[path] = (object["size"] as? NSNumber)?.int64Value ?? 0
        }
        let grouping = ClipGrouping.group(Array(sizes.keys))
        func file(_ path: String) -> JSONObject { ["path": path, "size": sizes[path] ?? 0] }

        let url = manifest.deletingPathExtension().appendingPathExtension("clips.ndjson")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var lines = BufferedLines(handle: handle)
        let formats = grouping.formats.map(\.rawValue)
        try lines.append(["schema": CopydVersion.clipsSchema, "formats": formats])
        for group in grouping.groups {
            let files = group.members.map { file($0.path).merging(["role": $0.role.rawValue]) { $1 } }
            try lines.append(["name": group.name, "rule": group.rule.rawValue, "files": files])
        }
        try lines.append(["cardFiles": grouping.cardFiles.map(file), "clutter": grouping.clutter.map(file)])
        try lines.flush()
        return ["clipsPath": url.path, "formats": formats, "groupCount": grouping.groups.count]
    }
}
