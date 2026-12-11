import Foundation
import GRDB

/// Helper-owned side table linking an engine job to the client's identifiers
/// (the wildatheart offload uuid, destination labels). Kept out of
/// `LibraryKit`'s schema so the engine stays agnostic of who drives it.
public struct JobRef: Sendable, Equatable {
    public var jobId: String
    /// The client's id for this job — for wildatheart, the server offload uuid.
    public var externalRef: String?
    /// Free-form client metadata, stored as JSON and echoed back on events.
    public var metadataJSON: String?
}

public struct JobRefStore: Sendable {
    private let dbPool: DatabasePool

    public init(dbPool: DatabasePool) throws {
        self.dbPool = dbPool
        try dbPool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS copydJobRef (
                    jobId TEXT PRIMARY KEY NOT NULL REFERENCES copyJob(id) ON DELETE CASCADE,
                    externalRef TEXT,
                    metadataJSON TEXT
                );
                CREATE INDEX IF NOT EXISTS copydJobRef_externalRef ON copydJobRef(externalRef);
                """)
        }
    }

    public func save(_ ref: JobRef) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO copydJobRef (jobId, externalRef, metadataJSON) VALUES (?, ?, ?)",
                arguments: [ref.jobId, ref.externalRef, ref.metadataJSON]
            )
        }
    }

    public func load(jobId: String) -> JobRef? {
        try? dbPool.read { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT externalRef, metadataJSON FROM copydJobRef WHERE jobId = ?", arguments: [jobId]
            ) else { return nil }
            return JobRef(jobId: jobId, externalRef: row["externalRef"], metadataJSON: row["metadataJSON"])
        }
    }

    /// Fields merged into every job-scoped event/response so the client can
    /// route it without its own jobId → offload lookup.
    public func refFields(jobId: String) -> JSONObject {
        guard let ref = load(jobId: jobId) else { return [:] }
        var fields: JSONObject = [:]
        if let externalRef = ref.externalRef { fields["externalRef"] = externalRef }
        if let json = ref.metadataJSON, let data = json.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) {
            fields["metadata"] = object
        }
        return fields
    }
}
