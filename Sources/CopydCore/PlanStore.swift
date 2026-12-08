import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

/// wah-copyd: copy plans written by the launcher from the server's response
/// (`GET /offloads/{uuid}/plan`), one JSON object per line:
///
///     {"path": "<card-relative>", "action": "copy|skip|in_place",
///      "targetFolder": "Footage/D03/A/A001"}        // or "target": "<folder>/<path>"
///
/// Lines without `path` (a header or summary) are ignored. The file is
/// loaded into the `copydPlan` table in batches and looked up a directory at
/// a time, so plan size never affects memory.
public struct PlanStore: Sendable {
    let dbPool: DatabasePool

    public init(dbPool: DatabasePool) throws {
        self.dbPool = dbPool
        try dbPool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS copydPlan (
                    planId TEXT NOT NULL,
                    path TEXT NOT NULL,
                    action TEXT NOT NULL,
                    targetFolder TEXT,
                    PRIMARY KEY (planId, path)
                ) WITHOUT ROWID
                """)
        }
    }

    public struct Loaded: Sendable {
        public let planId: String
        public let entries: Int
    }

    /// Validates and stores a plan file; throws `CopydError.badRequest` on a
    /// malformed line (with its line number).
    public func load(from url: URL) throws -> Loaded {
        let planId = UUID().uuidString
        var batch: [(String, String, String?)] = []
        var count = 0
        func flush() throws {
            guard !batch.isEmpty else { return }
            let rows = batch
            batch = []
            try dbPool.write { db in
                for (path, action, folder) in rows {
                    try db.execute(
                        sql: "INSERT OR REPLACE INTO copydPlan (planId, path, action, targetFolder) VALUES (?, ?, ?, ?)",
                        arguments: [planId, path, action, folder]
                    )
                }
            }
        }
        do {
            var lineNumber = 0
            try NDJSONReader.forEachLine(of: url) { line in
                lineNumber += 1
                guard let entry = try Self.parse(line, lineNumber: lineNumber) else { return }
                batch.append(entry)
                count += 1
                if batch.count >= 2_000 { try flush() }
            }
            try flush()
        } catch {
            discard(planId: planId)
            throw error
        }
        return Loaded(planId: planId, entries: count)
    }

    static func parse(_ line: String, lineNumber: Int) throws -> (String, String, String?)? {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let object = try JSONLine.decode(line)
        guard let path = object["path"] as? String else { return nil }
        let actionRaw = object["action"] as? String ?? PlanAction.copy.rawValue
        guard let action = PlanAction(rawValue: actionRaw) else {
            throw CopydError.badRequest("plan line \(lineNumber): unknown action '\(actionRaw)'")
        }
        var folder = object["targetFolder"] as? String
        if folder == nil, let target = object["target"] as? String {
            guard target == path || target.hasSuffix("/" + path) else {
                throw CopydError.badRequest("plan line \(lineNumber): target must end with the card-relative path")
            }
            folder = target == path ? nil : String(target.dropLast(path.count + 1))
        }
        if let folder, !folder.isEmpty {
            do { try PlanDecision.validateTargetFolder(folder) } catch {
                throw CopydError.badRequest("plan line \(lineNumber): invalid target folder '\(folder)'")
            }
        }
        return (path, action.rawValue, folder?.isEmpty == true ? nil : folder)
    }

    public func source(planId: String) -> Source {
        Source(dbPool: dbPool, planId: planId)
    }

    public func discard(planId: String) {
        _ = try? dbPool.write { db in
            try db.execute(sql: "DELETE FROM copydPlan WHERE planId = ?", arguments: [planId])
        }
    }

    /// `CopyPlanSource` over a stored plan; counts paths it had no entry for.
    public final class Source: CopyPlanSource, @unchecked Sendable {
        let dbPool: DatabasePool
        let planId: String
        private let lock = NSLock()
        private var missing = 0

        init(dbPool: DatabasePool, planId: String) {
            self.dbPool = dbPool
            self.planId = planId
        }

        public var unplannedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return missing
        }

        public func decisions(for relativePaths: [String]) throws -> [String: PlanDecision] {
            var found: [String: PlanDecision] = [:]
            // Batches of 500 stay well under SQLite's bound-variable limit.
            for start in stride(from: 0, to: relativePaths.count, by: 500) {
                let chunk = Array(relativePaths[start..<min(start + 500, relativePaths.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let rows = try dbPool.read { db in
                    try Row.fetchAll(db, sql: """
                        SELECT path, action, targetFolder FROM copydPlan
                        WHERE planId = ? AND path IN (\(marks))
                        """, arguments: StatementArguments([planId] + chunk))
                }
                for row in rows {
                    guard let action = PlanAction(rawValue: row["action"]) else { continue }
                    found[row["path"]] = PlanDecision(action: action, targetFolder: row["targetFolder"])
                }
            }
            lock.lock()
            missing += relativePaths.count - found.count
            lock.unlock()
            return found
        }
    }
}

/// Re-run of a planned job: the original job's tasks are the plan (same
/// targets); files it didn't copy stay registered-only.
struct OriginalJobPlan: CopyPlanSource {
    let dbPool: DatabasePool
    let jobId: String
    let mode: JobMode

    func decisions(for relativePaths: [String]) throws -> [String: PlanDecision] {
        var found: [String: PlanDecision] = [:]
        for start in stride(from: 0, to: relativePaths.count, by: 500) {
            let chunk = Array(relativePaths[start..<min(start + 500, relativePaths.count)])
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows = try dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT relativePath, targetBase FROM copyTask
                    WHERE jobId = ? AND relativePath IN (\(marks))
                    """, arguments: StatementArguments([jobId] + chunk))
            }
            for row in rows {
                found[row["relativePath"]] = PlanDecision(
                    action: mode == .index ? .inPlace : .copy, targetFolder: row["targetBase"]
                )
            }
        }
        return found
    }

    /// Whether `jobId` was created from a plan (some targets set, or fewer
    /// tasks than registered files).
    static func wasPlanned(jobId: String, assetId: String?, db: Database) throws -> Bool {
        let targeted = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM copyTask WHERE jobId = ? AND targetBase IS NOT NULL", arguments: [jobId]
        ) ?? 0
        if targeted > 0 { return true }
        guard let assetId else { return false }
        let files = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file WHERE assetId = ?", arguments: [assetId]) ?? 0
        let tasks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM copyTask WHERE jobId = ?", arguments: [jobId]) ?? 0
        return files != tasks
    }
}

/// Reads a text file line by line in 1 MiB chunks.
enum NDJSONReader {
    static func forEachLine(of url: URL, _ body: (String) throws -> Void) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw CopydError.notFound("plan file \(url.path)")
        }
        defer { try? handle.close() }
        var pending = Data()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) } ?? Data()
            if chunk.isEmpty { break }
            pending.append(chunk)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                try body(String(decoding: pending[start..<newline], as: UTF8.self))
                start = pending.index(after: newline)
            }
            pending = Data(pending[start...])  // keep only the unfinished line
        }
        if !pending.isEmpty { try body(String(decoding: pending, as: UTF8.self)) }
    }
}
