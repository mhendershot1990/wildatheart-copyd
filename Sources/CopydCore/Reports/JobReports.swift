import CryptoKit
import Foundation
import GRDB
import LibraryKit

/// One report file written to disk.
public struct ProducedReport: Sendable, Equatable {
    public var format: ReportFormat
    public var path: String
    public var sha256: String
    public var bytes: Int64
    public var scope: ReportScope
    /// Set for a copy written next to a destination's ASC-MHL.
    public var destinationId: String?

    public var json: JSONObject {
        var object: JSONObject = ["format": format.rawValue, "path": path, "sha256": sha256, "bytes": bytes]
        switch scope {
        case .job:
            object["scope"] = "job"
        case let .folder(base):
            object["scope"] = "folder"
            object["targetBase"] = base ?? NSNull()
        }
        if let destinationId { object["destinationId"] = destinationId }
        return object
    }
}

/// Renders job reports and puts them where they belong.
public enum JobReports {
    /// `<label>_<first 8 of job id>_report.<ext>`, filesystem-safe.
    public static func fileName(label: String, jobId: String, format: ReportFormat) -> String {
        let unsafe = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var safe = label.components(separatedBy: unsafe).joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
        if safe.hasPrefix(".") { safe = "_" + safe.dropFirst() }
        if safe.isEmpty { safe = "job" }
        if safe.count > 80 { safe = String(safe.prefix(80)) }
        return "\(safe)_\(jobId.prefix(8))_report.\(format.fileExtension)"
    }

    /// Renders `formats` for `scope` into `directory`. Each file is written
    /// to a temp name in the same folder and renamed into place, so a reader
    /// never sees a half-written report.
    public static func render(
        dbPool: DatabasePool, jobId: String, scope: ReportScope, formats: [ReportFormat],
        directory: URL, ref: JSONObject = [:]
    ) throws -> [ProducedReport] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = JobReportSource(dbPool: dbPool, jobId: jobId, scope: scope)
        let summary = try source.summary(ref: ref)
        var produced: [ProducedReport] = []
        for format in formats {
            let url = directory.appendingPathComponent(fileName(label: summary.job.label, jobId: jobId, format: format))
            try writeAtomically(to: url) { temp in
                switch format {
                case .pdf: try JobReportPDF.write(source: source, summary: summary, to: temp)
                case .csv: try JobReportCSV.write(source: source, summary: summary, to: temp)
                case .ale: try JobReportALE.write(source: source, summary: summary, to: temp)
                }
            }
            let (digest, bytes) = try sha256(of: url)
            produced.append(ProducedReport(format: format, path: url.path, sha256: digest, bytes: bytes, scope: scope))
        }
        return produced
    }

    /// Writes per-target-folder reports into the `ascmhl/` folder of every
    /// destination that completed and has an ASC-MHL history there (the
    /// same folders the engine wrote manifests to). Reports inside `ascmhl/`
    /// are never picked up by a later scan, copy or verify of that folder.
    ///
    /// `jobReports` (already rendered for the whole job) are reused when the
    /// job has a single target folder; otherwise each folder's report is
    /// rendered once into `staging` and copied to each destination.
    /// Returns the copies written plus per-copy errors (a destination that
    /// can't be written doesn't stop the others).
    public static func placeNextToMHL(
        dbPool: DatabasePool, jobId: String, formats: [ReportFormat], jobReports: [ProducedReport],
        staging: URL, ref: JSONObject = [:]
    ) throws -> (reports: [ProducedReport], errors: [JSONObject]) {
        let (targets, allBases) = try dbPool.read { db -> ([Row], [String?]) in
            (try Row.fetchAll(db, sql: """
                SELECT DISTINCT d.destinationId, cd.rootPath, t.targetBase
                FROM copyTaskDestination d
                JOIN copyTask t ON t.id = d.taskId
                JOIN copyDestination cd ON cd.id = d.destinationId
                WHERE t.jobId = ? AND d.state = 'verified' AND cd.status = 'completed'
                ORDER BY t.targetBase, cd.rowid
                """, arguments: [jobId]),
             try String?.fetchAll(db, sql: "SELECT DISTINCT targetBase FROM copyTask WHERE jobId = ?", arguments: [jobId]))
        }
        guard !targets.isEmpty else { return ([], []) }

        var placed: [ProducedReport] = []
        var errors: [JSONObject] = []
        var byBase: [(base: String?, rows: [Row])] = []
        for row in targets {
            let base: String? = row["targetBase"]
            if let last = byBase.last, last.base == base {
                byBase[byBase.count - 1].rows.append(row)
            } else {
                byBase.append((base, [row]))
            }
        }

        defer { try? FileManager.default.removeItem(at: staging) }
        for (index, group) in byBase.enumerated() {
            let rendered: [ProducedReport]
            if allBases.count == 1, Set(jobReports.map(\.format)) == Set(formats) {
                rendered = jobReports
            } else {
                do {
                    rendered = try autoreleasepool {
                        try render(dbPool: dbPool, jobId: jobId, scope: .folder(group.base), formats: formats,
                                   directory: staging.appendingPathComponent("\(index)", isDirectory: true), ref: ref)
                    }
                } catch {
                    errors.append(["targetBase": group.base ?? NSNull(), "message": String(describing: error)])
                    continue
                }
            }
            for row in group.rows {
                var folder = URL(fileURLWithPath: row["rootPath"] as String)
                if let base = group.base { folder.appendPathComponent(base) }
                folder.appendPathComponent("ascmhl", isDirectory: true)
                guard FileManager.default.fileExists(atPath: folder.path) else { continue }
                for report in rendered {
                    let target = folder.appendingPathComponent((report.path as NSString).lastPathComponent)
                    do {
                        try writeAtomically(to: target) { temp in
                            try FileManager.default.copyItem(at: URL(fileURLWithPath: report.path), to: temp)
                        }
                        var copy = report
                        copy.path = target.path
                        copy.scope = .folder(group.base)
                        copy.destinationId = row["destinationId"]
                        placed.append(copy)
                    } catch {
                        errors.append([
                            "destinationId": row["destinationId"] as String, "path": target.path,
                            "message": String(describing: error),
                        ])
                    }
                }
            }
        }
        return (placed, errors)
    }

    // MARK: - Files

    static func writeAtomically(to url: URL, _ body: (URL) throws -> Void) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        do {
            try body(temp)
            guard rename(temp.path, url.path) == 0 else {
                throw CopydError.failed("cannot move report into place at \(url.path): \(String(cString: strerror(errno)))")
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    static func sha256(of url: URL) throws -> (String, Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) } ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), total)
    }
}
