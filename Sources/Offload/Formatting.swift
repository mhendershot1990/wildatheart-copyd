import Foundation
import LibraryKit
import SwiftUI

/// Small display-formatting helpers shared by the middle and right panes.
enum Formatting {
    static func duration(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func shortHash(_ hash: String?) -> String {
        guard let hash else { return "—" }
        return hash.count > 8 ? String(hash.prefix(8)) + "…" : hash
    }

    static func truncateMiddle(_ path: String, maxLength: Int = 48) -> String {
        guard path.count > maxLength else { return path }
        let keep = max((maxLength - 1) / 2, 4)
        return "\(path.prefix(keep))…\(path.suffix(keep))"
    }

    static func percent(_ count: Int, _ total: Int) -> String {
        guard total > 0 else { return "0%" }
        return String(format: "%.0f%%", Double(count) / Double(total) * 100)
    }

    /// Maps a `Table` sort-order comparator back to a `FileSort`, so a
    /// header click re-fetches from `LibraryQueries` rather than sorting the
    /// (partial, windowed) in-memory page.
    static func fileSort(for comparator: KeyPathComparator<FileRecord>) -> FileSort? {
        let ascending = comparator.order == .forward
        switch comparator.keyPath {
        case \FileRecord.fileName: return .name(ascending: ascending)
        case \FileRecord.sizeBytes: return .size(ascending: ascending)
        case \FileRecord.ext: return .ext(ascending: ascending)
        case \FileRecord.modDateSortKey: return .modDate(ascending: ascending)
        default: return nil
        }
    }

    static func symbolName(for kind: MediaKind) -> String {
        switch kind {
        case .video: return "film"
        case .image: return "photo"
        case .audio: return "waveform"
        case .sidecar: return "doc.text"
        case .other: return "doc"
        }
    }
}

extension FileRecord {
    /// A non-optional proxy for `modDate`, so it can back a `Comparable`
    /// `TableColumn` (nil dates sort as though they were the oldest).
    var modDateSortKey: Date { modDate ?? .distantPast }
}

// `FileRecord` already has a stored `id: String`; this just lets SwiftUI's
// `Table`/`ForEach` use it directly instead of threading `id: \.id` everywhere.
extension FileRecord: Identifiable {}
