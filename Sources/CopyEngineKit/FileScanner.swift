import Foundation
import LibraryKit
import UniformTypeIdentifiers

/// One file discovered by `FileScanner.scan`, before it has been written to the library.
public struct ScannedFile: Sendable, Equatable {
    public let relativePath: String
    public let fileName: String
    public let ext: String
    public let sizeBytes: Int64
    public let modDate: Date?
    public let mediaKind: MediaKind

    public init(
        relativePath: String,
        fileName: String,
        ext: String,
        sizeBytes: Int64,
        modDate: Date?,
        mediaKind: MediaKind
    ) {
        self.relativePath = relativePath
        self.fileName = fileName
        self.ext = ext
        self.sizeBytes = sizeBytes
        self.modDate = modDate
        self.mediaKind = mediaKind
    }
}

/// A folder that couldn't be listed. The scan stops: its files would
/// otherwise be missing from the offload with nothing to show for it.
public struct UnreadableFolderError: Error, Equatable, CustomStringConvertible {
    public let path: String
    public let reason: String

    public var description: String {
        "Can't read the folder \(path): \(reason) Check the card or drive, and that you have permission to open the folder, then scan again."
    }
}

/// Walks a source tree (a camera card volume or an arbitrary folder) and produces a
/// deterministic, filtered list of files ready to become `file` rows.
public enum FileScanner {
    /// Exact file/directory names that are never part of an offload — OS/volume
    /// bookkeeping, not media.
    private static let skipNames: Set<String> = [
        ".DS_Store", ".Spotlight-V100", ".fseventsd", ".Trashes",
        ".DocumentRevisions-V100", ".TemporaryItems", // macOS locks these on its own drives
    ]

    /// Directory name that, wherever it appears, is entirely skipped (ASC-MHL hash
    /// manifests some camera systems write alongside the media).
    private static let skipDirectoryName = "ascmhl"

    /// Known non-media sidecar extensions (lowercased, no dot).
    private static let sidecarExtensions: Set<String> = ["xml", "edl", "ale", "cdl", "txt"]

    /// Scans `root` recursively and returns every regular file found, sorted
    /// deterministically by `relativePath`.
    ///
    /// - Parameter filter: V2-M5, optional. `nil` (the default) is exactly
    ///   v1 behavior — no include/exclude filtering, and no additional
    ///   dotfile skip beyond the hard-coded junk list below. A non-`nil`
    ///   filter additionally: skips dot-prefixed files/directories when
    ///   `filter.skipHidden` (still on top of, never instead of, the hard
    ///   junk list, which is unconditional either way), and admits only
    ///   files that pass `filter.admits(relativePath:)`.
    public static func scan(root: URL, filter: FileFilter? = nil) throws -> [ScannedFile] {
        var results: [ScannedFile] = []
        try walk(root: root, filter: filter) { results.append(contentsOf: $0) }
        results.sort { $0.relativePath < $1.relativePath }
        return results
    }

    /// wah-copyd: streaming form of `scan`. Walks `root` depth-first, one
    /// directory at a time, calling `directory` with that directory's own
    /// (non-recursive) files — never the whole tree — so memory is bounded
    /// by the largest single directory rather than the card. Same skip rules,
    /// filter semantics and relative paths as `scan` (which is built on it).
    ///
    /// Directories are visited in sorted order and files arrive sorted by
    /// name within each call. Each directory listing is read inside its own
    /// `autoreleasepool`: `FileManager`/`URL` objects are autoreleased, and on
    /// a background thread with no drained pool a 250k-file walk otherwise
    /// retained ~1 GB of them until the thread exited. Throws
    /// `UnreadableFolderError` at the first folder it can't list.
    public static func walk(
        root: URL,
        filter: FileFilter? = nil,
        directory: ([ScannedFile]) throws -> Void
    ) throws {
        let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(resourceKeys)
        var stack: [(url: URL, relative: String)] = [(root, "")]

        while let (directoryURL, directoryRelative) = stack.popLast() {
            var files: [ScannedFile] = []
            var subdirectories: [(url: URL, relative: String)] = []

            try autoreleasepool {
                let entries: [URL]
                do {
                    entries = try FileManager.default.contentsOfDirectory(
                        at: directoryURL, includingPropertiesForKeys: resourceKeys, options: []
                    )
                } catch {
                    throw UnreadableFolderError(path: directoryURL.path, reason: error.localizedDescription)
                }

                for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let name = url.lastPathComponent
                    let values = try url.resourceValues(forKeys: keySet)
                    let isDirectory = values.isDirectory ?? false
                    // V2-M5: an *additional* dotfile skip, layered on top of the hard
                    // junk list, only when a filter opted into it — see `FileFilter.
                    // skipHidden`'s doc for why `filter == nil` never applies this.
                    let isExtraHiddenSkip = (filter?.skipHidden ?? false) && name.hasPrefix(".")
                    let relativePath = directoryRelative.isEmpty ? name : directoryRelative + "/" + name

                    if isDirectory {
                        let skip = name == skipDirectoryName || skipNames.contains(name)
                            || name.hasPrefix("._") || isExtraHiddenSkip
                        if !skip { subdirectories.append((url, relativePath)) }
                        continue
                    }

                    if skipNames.contains(name) || name.hasPrefix("._") || isExtraHiddenSkip {
                        continue
                    }
                    if let filter, !filter.admits(relativePath: relativePath) {
                        continue
                    }

                    let ext = url.pathExtension.lowercased()
                    files.append(
                        ScannedFile(
                            relativePath: relativePath,
                            fileName: name,
                            ext: ext,
                            sizeBytes: Int64(values.fileSize ?? 0),
                            modDate: values.contentModificationDate,
                            mediaKind: mediaKind(forExtension: ext)
                        )
                    )
                }
            }

            if !files.isEmpty {
                try directory(files)
            }
            // Reverse so the stack pops subdirectories in sorted order.
            stack.append(contentsOf: subdirectories.reversed())
        }
    }

    /// Classifies a file extension into a `MediaKind`. V2-M1: `MediaClassifier`'s
    /// fixed pro-format table (RED/ARRI/etc.) is consulted first; only an
    /// extension it doesn't recognize falls through to the original v1 logic —
    /// UTType conformance decides video/image/audio, a fixed sidecar-extension
    /// list catches known non-media production files (XML/EDL/ALE/CDL/TXT), and
    /// everything else is `.other`.
    static func mediaKind(forExtension ext: String) -> MediaKind {
        if let kind = MediaClassifier.mediaKind(forExtension: ext) {
            return kind
        }
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) || type.conforms(to: .video) {
                return .video
            }
            if type.conforms(to: .image) {
                return .image
            }
            if type.conforms(to: .audio) {
                return .audio
            }
        }
        if sidecarExtensions.contains(ext) {
            return .sidecar
        }
        return .other
    }
}
