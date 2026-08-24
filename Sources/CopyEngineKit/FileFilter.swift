import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// V2-M5: an optional include/exclude/skip-hidden filter `FileScanner.scan`
/// can apply while walking a source tree. Persisted on `copyJob.filterJSON`
/// as plain JSON (`CopyEngineKit` owns the type; `LibraryKit` stores it as
/// opaque text, same convention as `hashAlgos`/`extraHashes`).
public struct FileFilter: Codable, Sendable, Equatable {
    /// Glob patterns (matched against a file's `relativePath` via `fnmatch`)
    /// a file must match at least one of to be included. Empty (the
    /// default) means "no include restriction — every file passes this
    /// check".
    public var include: [String]

    /// Glob patterns a file must match NONE of. Checked after `include`, and
    /// wins over it if a path happens to match both an include and an
    /// exclude pattern — simplest, most common semantics for "exclude always
    /// wins".
    public var exclude: [String]

    /// Whether files/directories whose name starts with `.` — beyond the
    /// small hard-coded junk list `FileScanner` already always skips
    /// (`.DS_Store`, `._*` AppleDouble files, `ascmhl` folders) — are also
    /// skipped. Default `true`.
    ///
    /// Semantics note (deliberately simplest-correct, per the milestone):
    /// this only ever matters when a caller actually passes a `FileFilter`.
    /// `FileScanner.scan(root:filter:)`'s default `filter: nil` is
    /// untouched v1 behavior — the hard junk list only, no generic dotfile
    /// skip at all — so `skipHidden`'s `true` default only takes effect once
    /// a job opts into filtering in the first place; it does not retroactively
    /// change what an unfiltered scan skips.
    public var skipHidden: Bool

    public init(include: [String] = [], exclude: [String] = [], skipHidden: Bool = true) {
        self.include = include
        self.exclude = exclude
        self.skipHidden = skipHidden
    }

    /// Whether `relativePath` passes this filter's include/exclude rules
    /// (not `skipHidden`, which `FileScanner` applies separately during
    /// traversal itself, including to directories).
    func admits(relativePath: String) -> Bool {
        if !exclude.isEmpty, exclude.contains(where: { Self.matches(glob: $0, path: relativePath) }) {
            return false
        }
        if !include.isEmpty, !include.contains(where: { Self.matches(glob: $0, path: relativePath) }) {
            return false
        }
        return true
    }

    private static func matches(glob: String, path: String) -> Bool {
        fnmatch(glob, path, 0) == 0
    }
}

/// Encodes/decodes `copyJob.filterJSON`.
public enum FileFilterJSON {
    public static func encode(_ filter: FileFilter?) -> String? {
        guard let filter else { return nil }
        guard let data = try? JSONEncoder().encode(filter), let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }

    public static func decode(_ json: String?) -> FileFilter? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(FileFilter.self, from: data)
    }
}
