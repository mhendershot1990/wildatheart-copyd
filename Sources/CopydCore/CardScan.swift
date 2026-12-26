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

    /// `frameExtensions`: which extensions may form image sequences
    /// (`ClipDetector.defaultFrameExtensions` when the client sent none).
    public static func run(
        root: URL, filter: FileFilter?, manifestsDir: URL,
        frameExtensions: Set<String> = ClipDetector.defaultFrameExtensions
    ) throws -> Result {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CopydError.notFound("source folder \(root.path)")
        }

        // Streamed: one directory at a time (clip detection is per
        // directory, exactly like job creation), straight into the manifest.
        let card = CardDetector.detect(root: root)
        let url = manifestsDir.appendingPathComponent("\(UUID().uuidString.lowercased()).ndjson")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        var finished = false
        defer {
            try? handle.close()
            if !finished { try? FileManager.default.removeItem(at: url) }
        }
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

        var fileCount = 0
        var clipCount = 0
        var totalBytes: Int64 = 0
        var kinds: [String: Int] = [:]
        try FileScanner.walk(root: root, filter: filter) { files in
            try autoreleasepool {
                let clips = ClipDetector.detect(files: files, frameExtensions: frameExtensions)
                clipCount += clips.count
                var clipByPath: [String: String] = [:]
                for clip in clips {
                    for member in clip.memberRelativePaths { clipByPath[member] = clip.name }
                }
                for file in files {
                    fileCount += 1
                    totalBytes += file.sizeBytes
                    kinds[file.mediaKind.rawValue, default: 0] += 1
                    var line: JSONObject = ["path": file.relativePath, "size": file.sizeBytes, "kind": file.mediaKind.rawValue]
                    if let mtime = file.modDate { line["mtime"] = JSONLine.timestamp(mtime) }
                    if let clip = clipByPath[file.relativePath] { line["clip"] = clip }
                    try buffer.append(line)
                }
            }
        }
        try buffer.append(["summary": ["files": fileCount, "bytes": totalBytes, "clips": clipCount]])
        try buffer.flush()
        finished = true

        return Result(
            manifestURL: url, fileCount: fileCount, totalBytes: totalBytes, clipCount: clipCount,
            vendor: card.vendor, reelName: card.reelName, isCameraCard: card.isCameraCard, kinds: kinds
        )
    }
}
