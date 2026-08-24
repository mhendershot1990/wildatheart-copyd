import Foundation

/// Errors `CSVExporter` can throw.
public enum CSVExportError: Error, Sendable {
    case cannotCreateFile
}

/// Writes an RFC-4180-quoted CSV of a job's or asset's file rows, streaming
/// batch-by-batch from `ReportDataSource` (never materializing every row in
/// memory) and appending incrementally via `FileHandle`.
///
/// Column set (fixed, same for both scopes — job-scope rows simply leave the
/// media-metadata columns `ReportDataSource` can't fill from a `copyTask`
/// blank): `relativePath,fileName,sizeBytes,mediaKind,clipName,codec,
/// resolution,durationSec,timecode,xxh64,xxh3_64,md5,sha1,sha256,c4,
/// verifiedCopies`.
public enum CSVExporter {
    public static let columns = [
        "relativePath", "fileName", "sizeBytes", "mediaKind", "clipName", "codec", "resolution",
        "durationSec", "timecode", "xxh64", "xxh3_64", "md5", "sha1", "sha256", "c4", "verifiedCopies",
    ]

    public static func exportJobReport(jobId: String, dataSource: ReportDataSource, to url: URL) throws {
        try export(to: url) { handle in
            try dataSource.forEachJobFileRow(jobId: jobId, batchSize: 500) { rows in
                try write(rows, to: handle)
            }
        }
    }

    public static func exportAssetReport(assetId: String, dataSource: ReportDataSource, to url: URL) throws {
        try export(to: url) { handle in
            try dataSource.forEachAssetFileRow(assetId: assetId, batchSize: 500) { rows in
                try write(rows, to: handle)
            }
        }
    }

    // MARK: - Writing

    private static func export(to url: URL, _ body: (FileHandle) throws -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CSVExportError.cannotCreateFile
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data((columns.joined(separator: ",") + "\r\n").utf8))
        try body(handle)
    }

    private static func write(_ rows: [ReportFileRow], to handle: FileHandle) throws {
        guard !rows.isEmpty else { return }
        var buffer = ""
        for row in rows {
            let fields: [String] = [
                row.relativePath,
                row.fileName,
                String(row.sizeBytes),
                row.mediaKind ?? "",
                row.clipName ?? "",
                row.codec ?? "",
                row.resolution ?? "",
                row.durationSec.map { String($0) } ?? "",
                row.timecode ?? "",
                row.hashes["xxh64"] ?? "",
                row.hashes["xxh3_64"] ?? "",
                row.hashes["md5"] ?? "",
                row.hashes["sha1"] ?? "",
                row.hashes["sha256"] ?? "",
                row.hashes["c4"] ?? "",
                String(row.verifiedCopies),
            ]
            buffer += fields.map(quote).joined(separator: ",") + "\r\n"
        }
        try handle.write(contentsOf: Data(buffer.utf8))
    }

    /// RFC-4180 quoting: any field containing a comma, quote, or line break
    /// is wrapped in quotes, with embedded quotes doubled.
    private static func quote(_ field: String) -> String {
        guard field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") else {
            return field
        }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
