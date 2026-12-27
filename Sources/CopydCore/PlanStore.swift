import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

/// wah-copyd: copy plans written by the launcher from the server's response
/// (`GET /copy-jobs/{uuid}/plan`), one JSON object per line:
///
///     {"path": "<card-relative>", "action": "copy|skip|in_place",
///      "targets": {"<destination root>": "<path under it>"}}
///
/// Lines without `path` (a header or summary) are ignored. The file is
/// loaded into the `copydPlan` tables in batches and looked up a directory at
/// a time, so plan size never affects memory.
public struct PlanStore: Sendable {
    let dbPool: DatabasePool

    /// A plan line, ready to store.
    struct Entry {
        let path: String
        let decision: PlanDecision
    }

    public init(dbPool: DatabasePool) throws {
        self.dbPool = dbPool
        try dbPool.write { db in
            // Plans only live while a job is being created, so a table from an
            // older version is simply replaced.
            if try !db.tableExists("copydPlanTarget"), try db.tableExists("copydPlan") {
                try db.drop(table: "copydPlan")
            }
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS copydPlan (
                    planId TEXT NOT NULL,
                    path TEXT NOT NULL,
                    action TEXT NOT NULL,
                    PRIMARY KEY (planId, path)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS copydPlanTarget (
                    planId TEXT NOT NULL,
                    path TEXT NOT NULL,
                    root TEXT NOT NULL,
                    folder TEXT,
                    pathInFolder TEXT,
                    targetKey TEXT NOT NULL,
                    PRIMARY KEY (planId, path, root)
                ) WITHOUT ROWID;
                CREATE UNIQUE INDEX IF NOT EXISTS copydPlanTarget_key ON copydPlanTarget(planId, targetKey);
                """)
        }
    }

    public struct Loaded: Sendable {
        public let planId: String
        public let entries: Int
    }

    /// Validates and stores a plan file for a job with these destinations;
    /// throws `CopydError.badRequest` on a malformed line (with its line number).
    public func load(from url: URL, destinations: [URL]) throws -> Loaded {
        let roots = Set(destinations.map(\.path))
        let planId = UUID().uuidString
        var batch: [Entry] = []
        var count = 0
        func flush() throws {
            guard !batch.isEmpty else { return }
            let rows = batch
            batch = []
            try dbPool.write { db in
                for entry in rows { try Self.insert(entry, planId: planId, db) }
            }
        }
        do {
            var lineNumber = 0
            try NDJSONReader.forEachLine(of: url) { line in
                lineNumber += 1
                guard let entry = try Self.parse(line, lineNumber: lineNumber, roots: roots) else { return }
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

    private static func insert(_ entry: Entry, planId: String, _ db: Database) throws {
        // A path listed twice: the last line counts.
        try db.execute(sql: "DELETE FROM copydPlanTarget WHERE planId = ? AND path = ?", arguments: [planId, entry.path])
        try db.execute(
            sql: "INSERT OR REPLACE INTO copydPlan (planId, path, action) VALUES (?, ?, ?)",
            arguments: [planId, entry.path, entry.decision.action.rawValue]
        )
        for (root, target) in entry.decision.targets {
            let whole = "\(root)/\(target.resolved(for: entry.path))"
            do {
                try db.execute(sql: """
                    INSERT INTO copydPlanTarget (planId, path, root, folder, pathInFolder, targetKey)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [planId, entry.path, root, target.folder, target.pathInFolder, sameOnDisk(whole)])
            } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
                throw CopydError.badRequest("two files would be copied to '\(whole)'")
            }
        }
    }

    /// Mac drives usually ignore case and how accents are written.
    private static func sameOnDisk(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func parse(_ line: String, lineNumber: Int, roots: Set<String>) throws -> Entry? {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let object = try JSONLine.decode(line)
        guard let path = object["path"] as? String else { return nil }
        let actionRaw = object["action"] as? String ?? PlanAction.copy.rawValue
        guard let action = PlanAction(rawValue: actionRaw) else {
            throw CopydError.badRequest("plan line \(lineNumber): unknown action '\(actionRaw)'")
        }
        guard action == .copy else { return Entry(path: path, decision: PlanDecision(action: action)) }
        guard let planned = object["targets"] as? [String: String], !planned.isEmpty else {
            throw CopydError.badRequest("plan line \(lineNumber): a file to copy needs targets")
        }
        var targets: [String: PlanTarget] = [:]
        for (named, target) in planned {
            let root = named.count > 1 && named.hasSuffix("/") ? String(named.dropLast()) : named
            // An index job has no destinations and ignores files to copy.
            guard roots.isEmpty || roots.contains(root) else {
                throw CopydError.badRequest("plan line \(lineNumber): '\(named)' is not one of the destinations")
            }
            do {
                targets[root] = try PlanTarget(target, path: path)
            } catch let CopyPlanError.invalidTarget(target) {
                throw CopydError.badRequest("plan line \(lineNumber): invalid target '\(target)'")
            } catch let CopyPlanError.fileNameChanged(target) {
                throw CopydError.badRequest("plan line \(lineNumber): target must keep the file's name '\(target)'")
            }
        }
        return Entry(path: path, decision: PlanDecision(action: action, targets: targets))
    }

    public func source(planId: String) -> Source {
        Source(dbPool: dbPool, planId: planId)
    }

    public func discard(planId: String) {
        _ = try? dbPool.write { db in
            try db.execute(sql: "DELETE FROM copydPlan WHERE planId = ?", arguments: [planId])
            try db.execute(sql: "DELETE FROM copydPlanTarget WHERE planId = ?", arguments: [planId])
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
                        SELECT p.path, p.action, t.root, t.folder, t.pathInFolder FROM copydPlan p
                        LEFT JOIN copydPlanTarget t ON t.planId = p.planId AND t.path = p.path
                        WHERE p.planId = ? AND p.path IN (\(marks))
                        """, arguments: StatementArguments([planId] + chunk))
                }
                for row in rows {
                    guard let action = PlanAction(rawValue: row["action"]) else { continue }
                    let path: String = row["path"]
                    if let root: String = row["root"] {
                        found[path, default: PlanDecision(action: action)].targets[root] =
                            PlanTarget(folder: row["folder"], pathInFolder: row["pathInFolder"])
                    } else {
                        found[path] = PlanDecision(action: action)
                    }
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
                    SELECT t.relativePath, cd.rootPath, d.targetBase, d.pathInTarget FROM copyTask t
                    LEFT JOIN copyTaskDestination d ON d.taskId = t.id
                    LEFT JOIN copyDestination cd ON cd.id = d.destinationId
                    WHERE t.jobId = ? AND t.relativePath IN (\(marks))
                    """, arguments: StatementArguments([jobId] + chunk))
            }
            for row in rows {
                let decision = PlanDecision(action: mode == .index ? .inPlace : .copy)
                let path: String = row["relativePath"]
                guard let root: String = row["rootPath"] else {
                    found[path] = decision
                    continue
                }
                found[path, default: decision].targets[root] =
                    PlanTarget(folder: row["targetBase"], pathInFolder: row["pathInTarget"])
            }
        }
        return found
    }

    /// Whether `jobId` was created from a plan (some targets set, fewer tasks
    /// than registered files, or files that skip a destination).
    static func wasPlanned(jobId: String, assetId: String?, db: Database) throws -> Bool {
        let targeted = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM copyTask WHERE jobId = ? AND (targetBase IS NOT NULL OR pathInTarget IS NOT NULL)",
            arguments: [jobId]
        ) ?? 0
        if targeted > 0 { return true }
        let skipsOne = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM copyTask t JOIN copyDestination cd ON cd.jobId = t.jobId
                WHERE t.jobId = ? AND NOT EXISTS (
                    SELECT 1 FROM copyTaskDestination d WHERE d.taskId = t.id AND d.destinationId = cd.id))
            """, arguments: [jobId]) ?? false
        if skipsOne { return true }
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
