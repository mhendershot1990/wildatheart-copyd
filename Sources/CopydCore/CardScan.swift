import CopyEngineKit
import Foundation
import LibraryKit

/// `scan`: walks a card (file-system metadata only — no file contents),
/// detects the camera vendor/reel, groups files into clips, writes the full
/// manifest to an NDJSON file and returns only a summary.
///
/// The client never receives the full file list over the pipe — it uploads
/// the manifest file to the server in pages — so a 250k-file card costs the
/// launcher nothing.
///
/// Manifest (`wah-manifest/1`), one object per line:
/// 1. header `{"schema", "root", "vendor", "reelName", "isCameraCard", "scannedAt"}`
/// 2. per file `{"path", "size", "mtime", "kind", "clip"?}`
/// 3. footer `{"summary": {"files", "bytes", "clips"}}`
public enum CardScan {
    public struct Result {
        public var manifestURL: URL
        public var fileCount: Int
        public var totalBytes: Int64
        public var clipCount: Int
        public var vendor: CameraVendor?
        public var reelName: String?
        public var isCameraCard: Bool
        public var kinds: [String: Int]

        public var json: JSONObject {
            var object: JSONObject = [
                "manifestPath": manifestURL.path,
                "fileCount": fileCount,
                "totalBytes": totalBytes,
                "clipCount": clipCount,
                "isCameraCard": isCameraCard,
                "kinds": kinds,
            ]
            object["vendor"] = vendor?.rawValue ?? NSNull()
            object["reelName"] = reelName ?? NSNull()
            return object
        }
    }

    public static func run(root: URL, filter: FileFilter?, manifestsDir: URL) throws -> Result {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CopydError.notFound("source folder \(root.path)")
        }

        let files = try FileScanner.scan(root: root, filter: filter)
        let clips = ClipDetector.detect(files: files)
        let card = CardDetector.detect(root: root)

        var clipByPath: [String: String] = [:]
        for clip in clips {
            for member in clip.memberRelativePaths { clipByPath[member] = clip.name }
        }

        let url = manifestsDir.appendingPathComponent("\(UUID().uuidString.lowercased()).ndjson")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var buffer = BufferedLines(handle: handle)

        var header: JSONObject = [
            "schema": CopydVersion.manifestSchema,
            "root": root.path,
            "isCameraCard": card.isCameraCard,
            "scannedAt": JSONLine.timestamp(Date()),
        ]
        header["vendor"] = card.vendor?.rawValue ?? NSNull()
        header["reelName"] = card.reelName ?? NSNull()
        try buffer.append(header)

        var totalBytes: Int64 = 0
        var kinds: [String: Int] = [:]
        for file in files {
            totalBytes += file.sizeBytes
            kinds[file.mediaKind.rawValue, default: 0] += 1
            var line: JSONObject = ["path": file.relativePath, "size": file.sizeBytes, "kind": file.mediaKind.rawValue]
            if let mtime = file.modDate { line["mtime"] = JSONLine.timestamp(mtime) }
            if let clip = clipByPath[file.relativePath] { line["clip"] = clip }
            try buffer.append(line)
        }
        try buffer.append(["summary": ["files": files.count, "bytes": totalBytes, "clips": clips.count]])
        try buffer.flush()

        return Result(
            manifestURL: url, fileCount: files.count, totalBytes: totalBytes, clipCount: clips.count,
            vendor: card.vendor, reelName: card.reelName, isCameraCard: card.isCameraCard, kinds: kinds
        )
    }
}
