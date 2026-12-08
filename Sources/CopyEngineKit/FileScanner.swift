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

/// Walks a source tree (a camera card volume or an arbitrary folder) and produces a
/// deterministic, filtered list of files ready to become `file` rows.
public enum FileScanner {
    /// Exact file/directory names that are never part of an offload — OS/volume
    /// bookkeeping, not media.
    private static let skipNames: Set<String> = [
        ".DS_Store", ".Spotlight-V100", ".fseventsd", ".Trashes",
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
        let fm = FileManager.default
        let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]

        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: resourceKeys,
            options: [],
            errorHandler: { _, _ in true } // keep going past unreadable entries
        ) else {
            return []
        }

        // `FileManager`'s enumerator resolves symlinks in the directories it walks
        // (e.g. macOS's /var -> /private/var), so URLs it yields can have a
        // different resolved path than the exact `root` URL passed in. Resolving
        // each yielded URL back down (this normalizes away a leading `/private`)
        // keeps it comparable to `root`.
        //
        // wah-copyd fix: the ROOT must be normalized the same way before
        // counting its components. `resolvingSymlinksInPath` strips a leading
        // `/private` (`/private/tmp/x` -> `/tmp/x`), so a root passed in its
        // already-resolved `/private/...` form used to be one component longer
        // than the URLs it was compared to, silently dropping the first folder
        // level from every relative path (and making every copy fail).
        let rootComponentCount = root.resolvingSymlinksInPath().pathComponents.count
        var results: [ScannedFile] = []

        for case let rawURL as URL in enumerator {
            let url = rawURL.resolvingSymlinksInPath()
            let name = url.lastPathComponent
            let values = try rawURL.resourceValues(forKeys: Set(resourceKeys))
            let isDirectory = values.isDirectory ?? false
            // V2-M5: an *additional* dotfile skip, layered on top of the hard
            // junk list, only when a filter opted into it — see `FileFilter.
            // skipHidden`'s doc for why `filter == nil` never applies this.
            let isExtraHiddenSkip = (filter?.skipHidden ?? false) && name.hasPrefix(".")

            if isDirectory {
                if name == skipDirectoryName || skipNames.contains(name) || name.hasPrefix("._") || isExtraHiddenSkip {
                    enumerator.skipDescendants()
                }
                continue
            }

            if skipNames.contains(name) || name.hasPrefix("._") || isExtraHiddenSkip {
                continue
            }

            let relativeComponents = url.pathComponents.dropFirst(rootComponentCount)
            let relativePath = relativeComponents.joined(separator: "/")

            if let filter, !filter.admits(relativePath: relativePath) {
                continue
            }

            let ext = url.pathExtension.lowercased()
            let sizeBytes = Int64(values.fileSize ?? 0)

            results.append(
                ScannedFile(
                    relativePath: relativePath,
                    fileName: name,
                    ext: ext,
                    sizeBytes: sizeBytes,
                    modDate: values.contentModificationDate,
                    mediaKind: mediaKind(forExtension: ext)
                )
            )
        }

        results.sort { $0.relativePath < $1.relativePath }
        return results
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
