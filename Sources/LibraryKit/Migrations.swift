import GRDB

/// The library's schema migrations.
///
/// ## Rollbacks: rules for every new migration
///
/// The launcher can roll a Mac back to an older build, so an OLDER helper may
/// open a store that a NEWER helper already migrated. GRDB ignores applied
/// migrations it doesn't know (it doesn't throw), so the older binary just
/// runs against the newer schema. The `schemaCompat` table (created by "v10")
/// decides whether that is safe: it holds `minReaderLevel`, the lowest
/// `Migrations.readerLevel` that can use the store. `LibraryBundle.open`
/// checks it read-only before migrating and throws
/// `LibraryError.storeNewerThanHelper` (never erasing or rewriting the store)
/// when this binary is too old.
///
/// - **Additive** changes don't bump the marker: a new table, a new nullable
///   column, or a new column with a DEFAULT; a new index. Older code ignores
///   them, and the rows it inserts get NULL/the default, so newer code must
///   cope with that.
/// - **Breaking** changes do bump it: renaming or dropping a table/column,
///   a new NOT NULL column without a default, a narrower CHECK, a change to
///   what an existing column means, or data older code would misread. In the
///   migration, call `try Migrations.requireReaderLevel(N, by: "<id>", db)`
///   and raise `readerLevel` to `N` in the same commit.
/// - Never edit or reorder a migration that has shipped.
enum Migrations {
    /// The schema compatibility level this binary understands. Raise it (and
    /// call `requireReaderLevel` in the migration) only for a breaking change.
    static let readerLevel = 4

    /// Marks the store as unusable by binaries whose `readerLevel` is below
    /// `level`. Call from inside a breaking migration; never lowers the level.
    static func requireReaderLevel(_ level: Int, by migration: String, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE schemaCompat SET minReaderLevel = ?, setBy = ? WHERE id = 1 AND minReaderLevel < ?",
            arguments: [level, migration, level]
        )
    }

    /// Builds a `DatabaseMigrator` with all registered migrations, in order.
    /// Tests that need a database frozen at an earlier schema version call
    /// `migrate(_:upTo:)` on the result — a plain GRDB `DatabaseMigrator`
    /// API, already used by this file's own "vN-to-vN+1" migration tests —
    /// rather than anything special-cased here.
    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: FolderRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("parentId", .text).references(FolderRecord.databaseTableName, onDelete: .restrict)
                t.column("name", .text).notNull()
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
            }
            try db.create(
                index: "idx_folder_parent",
                on: FolderRecord.databaseTableName,
                columns: ["parentId"],
                ifNotExists: true
            )

            try db.create(table: AssetRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("folderId", .text).notNull()
                    .references(FolderRecord.databaseTableName, onDelete: .restrict)
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull().check { ["cameraCard", "folder"].contains($0) }
                t.column("originVolumeName", .text)
                t.column("originVolumeUUID", .text)
                t.column("originPath", .text).notNull()
                t.column("registeredAt", .datetime).notNull()
                t.column("registrationMode", .text).notNull().check { ["offload", "indexed"].contains($0) }
                t.column("totalBytes", .integer).notNull().defaults(to: 0)
                t.column("fileCount", .integer).notNull().defaults(to: 0)
                t.column("notes", .text)
            }
            try db.create(
                index: "idx_asset_folder",
                on: AssetRecord.databaseTableName,
                columns: ["folderId"],
                ifNotExists: true
            )

            try db.create(table: FileRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("assetId", .text).notNull()
                    .references(AssetRecord.databaseTableName, onDelete: .cascade)
                t.column("relativePath", .text).notNull()
                t.column("fileName", .text).notNull()
                t.column("ext", .text).notNull()
                t.column("sizeBytes", .integer).notNull()
                t.column("modDate", .datetime)
                t.column("mediaKind", .text).notNull()
                    .check { ["video", "image", "audio", "sidecar", "other"].contains($0) }
                t.column("xxh64", .text)
                t.column("hashedAt", .datetime)
                t.column("thumbState", .text).notNull().defaults(to: "none")
                    .check { ["none", "pending", "done", "unsupported", "failed"].contains($0) }
                t.column("durationSec", .double)
                t.column("codec", .text)
                t.column("resolution", .text)
                t.column("timecode", .text)
                t.uniqueKey(["assetId", "relativePath"])
            }
            try db.create(
                index: "idx_file_asset",
                on: FileRecord.databaseTableName,
                columns: ["assetId"],
                ifNotExists: true
            )
            try db.create(
                index: "idx_file_asset_name",
                on: FileRecord.databaseTableName,
                columns: ["assetId", "fileName"],
                ifNotExists: true
            )

            try db.create(table: FileInstanceRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("fileId", .text).notNull()
                    .references(FileRecord.databaseTableName, onDelete: .cascade)
                t.column("rootPath", .text).notNull()
                t.column("absolutePath", .text).notNull()
                t.column("xxh64", .text).notNull()
                t.column("verifiedAt", .datetime)
                t.column("status", .text).notNull()
                    .check { ["written", "verified", "failed"].contains($0) }
            }
            try db.create(
                index: "idx_instance_file",
                on: FileInstanceRecord.databaseTableName,
                columns: ["fileId"],
                ifNotExists: true
            )

            try db.create(table: CopyJobRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("createdAt", .datetime).notNull()
                t.column("label", .text).notNull()
                t.column("state", .text).notNull().check { [
                    "scheduled", "running", "paused", "suspended", "cancelled", "failed", "completed",
                ].contains($0) }
                t.column("mode", .text).notNull().check { ["offload", "index"].contains($0) }
                t.column("sourcePath", .text).notNull()
                t.column("sourceVolumeUUID", .text)
                t.column("assetId", .text).references(AssetRecord.databaseTableName)
                t.column("bytesTotal", .integer).notNull().defaults(to: 0)
                t.column("bytesDone", .integer).notNull().defaults(to: 0)
                t.column("filesTotal", .integer).notNull().defaults(to: 0)
                t.column("filesDone", .integer).notNull().defaults(to: 0)
                t.column("startedAt", .datetime)
                t.column("finishedAt", .datetime)
                t.column("errorSummary", .text)
            }

            try db.create(table: CopyDestinationRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("jobId", .text).notNull()
                    .references(CopyJobRecord.databaseTableName, onDelete: .cascade)
                t.column("rootPath", .text).notNull()
                t.column("volumeUUID", .text)
            }

            try db.create(table: CopyTaskRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("jobId", .text).notNull()
                    .references(CopyJobRecord.databaseTableName, onDelete: .cascade)
                t.column("fileId", .text).references(FileRecord.databaseTableName)
                t.column("sourcePath", .text).notNull()
                t.column("relativePath", .text).notNull()
                t.column("sizeBytes", .integer).notNull()
                t.column("state", .text).notNull()
                    .check { ["pending", "copying", "verifying", "done", "failed"].contains($0) }
                t.column("sourceXXH64", .text)
                t.column("attempt", .integer).notNull().defaults(to: 0)
                t.column("errorMessage", .text)
            }
            try db.create(
                index: "idx_task_job_state",
                on: CopyTaskRecord.databaseTableName,
                columns: ["jobId", "state"],
                ifNotExists: true
            )

            try db.create(table: CopyTaskDestinationRecord.databaseTableName) { t in
                t.column("taskId", .text).notNull()
                    .references(CopyTaskRecord.databaseTableName, onDelete: .cascade)
                t.column("destinationId", .text).notNull()
                    .references(CopyDestinationRecord.databaseTableName, onDelete: .cascade)
                t.column("state", .text).notNull()
                    .check { ["pending", "written", "verified", "failed"].contains($0) }
                t.column("destXXH64", .text)
                t.primaryKey(["taskId", "destinationId"])
            }
        }

        // V2-M1: pro-format clip model. New table + two ADD COLUMNs only — no
        // CHECK-constraint rebuild needed, per the milestone's standing
        // constraints. Never touches "v1" above.
        migrator.registerMigration("v2") { db in
            try db.create(table: ClipRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("assetId", .text).notNull()
                    .references(AssetRecord.databaseTableName, onDelete: .cascade)
                t.column("name", .text).notNull()
                t.column("clipType", .text).notNull().check { ["imageSequence", "redClip"].contains($0) }
                t.column("directoryPath", .text).notNull()
                t.column("ext", .text).notNull()
                t.column("frameCount", .integer).notNull()
                t.column("firstFrame", .integer)
                t.column("lastFrame", .integer)
                t.column("totalBytes", .integer).notNull()
            }
            try db.create(
                index: "idx_clip_asset",
                on: ClipRecord.databaseTableName,
                columns: ["assetId"],
                ifNotExists: true
            )

            try db.alter(table: FileRecord.databaseTableName) { t in
                t.add(column: "clipId", .text).references(ClipRecord.databaseTableName, onDelete: .setNull)
            }
            try db.create(
                index: "idx_file_clip",
                on: FileRecord.databaseTableName,
                columns: ["clipId"],
                ifNotExists: true
            )
        }

        // V2-M2: camera-card intelligence. Two ADD COLUMNs on `asset` only —
        // `CardDetector`'s vendor guess and best-effort reel name. No
        // CHECK-constraint rebuild needed (same reasoning as "v2" above).
        // Never touches "v1"/"v2" above.
        migrator.registerMigration("v3") { db in
            try db.alter(table: AssetRecord.databaseTableName) { t in
                t.add(column: "cameraVendor", .text)
                t.add(column: "reelName", .text)
            }
        }

        // V2-M3: HashKit — multi-algorithm hashing + verification modes.
        //
        // - New `fileHash` table: one row per (file, non-xxh64 algorithm).
        // - `copyJob.mode`'s CHECK must widen to accept 'verify'/'mhlVerify',
        //   plus two new NOT NULL columns (`hashAlgos`, `verifyMode`).
        //   SQLite has no `ALTER ... CHECK`, so this is the standard
        //   create-copy-drop-rename table rebuild. GRDB migrations run with
        //   foreign keys *deferred* by default (checked once at commit,
        //   not per-statement) — exactly what this needs: `copyDestination.
        //   jobId`/`copyTask.jobId` keep pointing at the same `id` values
        //   throughout, so the deferred check at commit is satisfied once
        //   `copyJob_new` has been renamed back to `copyJob`.
        // - `copyTask.extraHashes` / `fileInstance.extraHashes`: plain
        //   ADD COLUMNs, no rebuild needed (same reasoning as "v2"/"v3").
        // Never touches "v1"/"v2"/"v3" above.
        migrator.registerMigration("v4") { db in
            try db.create(table: FileHashRecord.databaseTableName) { t in
                t.column("fileId", .text).notNull()
                    .references(FileRecord.databaseTableName, onDelete: .cascade)
                t.column("algo", .text).notNull()
                t.column("value", .text).notNull()
                t.column("hashedAt", .datetime).notNull()
                t.primaryKey(["fileId", "algo"])
            }

            try db.create(table: "copyJob_new") { t in
                t.column("id", .text).primaryKey()
                t.column("createdAt", .datetime).notNull()
                t.column("label", .text).notNull()
                t.column("state", .text).notNull().check { [
                    "scheduled", "running", "paused", "suspended", "cancelled", "failed", "completed",
                ].contains($0) }
                t.column("mode", .text).notNull()
                    .check { ["offload", "index", "verify", "mhlVerify"].contains($0) }
                t.column("sourcePath", .text).notNull()
                t.column("sourceVolumeUUID", .text)
                t.column("assetId", .text).references(AssetRecord.databaseTableName)
                t.column("bytesTotal", .integer).notNull().defaults(to: 0)
                t.column("bytesDone", .integer).notNull().defaults(to: 0)
                t.column("filesTotal", .integer).notNull().defaults(to: 0)
                t.column("filesDone", .integer).notNull().defaults(to: 0)
                t.column("startedAt", .datetime)
                t.column("finishedAt", .datetime)
                t.column("errorSummary", .text)
                t.column("hashAlgos", .text).notNull().defaults(to: "xxh64")
                t.column("verifyMode", .text).notNull().defaults(to: "standard")
                    .check { ["standard", "paranoid"].contains($0) }
            }
            try db.execute(sql: """
                INSERT INTO copyJob_new (
                    id, createdAt, label, state, mode, sourcePath, sourceVolumeUUID, assetId,
                    bytesTotal, bytesDone, filesTotal, filesDone, startedAt, finishedAt, errorSummary,
                    hashAlgos, verifyMode
                )
                SELECT
                    id, createdAt, label, state, mode, sourcePath, sourceVolumeUUID, assetId,
                    bytesTotal, bytesDone, filesTotal, filesDone, startedAt, finishedAt, errorSummary,
                    'xxh64', 'standard'
                FROM copyJob
                """)
            try db.drop(table: CopyJobRecord.databaseTableName)
            try db.rename(table: "copyJob_new", to: CopyJobRecord.databaseTableName)

            try db.alter(table: CopyTaskRecord.databaseTableName) { t in
                t.add(column: "extraHashes", .text)
            }
            try db.alter(table: FileInstanceRecord.databaseTableName) { t in
                t.add(column: "extraHashes", .text)
            }
        }

        // V2-M5: copy-engine "pro behaviors" + Settings.
        //
        // - `copyJob` gains four columns. `maxRetries`/`filterJSON`/
        //   `ejectSourceWhenDone` need no CHECK, but `preserveAttributes`
        //   does — and SQLite still has no `ALTER ... ADD COLUMN ... CHECK`,
        //   so once ANY new column needs one, the whole table gets the
        //   standard create-copy-drop-rename rebuild (same technique as
        //   "v4"'s `copyJob` rebuild) rather than splitting into a rebuild
        //   for one column plus plain ADD COLUMNs for the other three —
        //   simplest to reason about as a single new shape.
        // - `copyDestination.status` is a brand new NOT NULL CHECK'd column
        //   with no pre-existing data to preserve beyond the row's other
        //   columns, so it gets the same rebuild treatment.
        // Never touches "v1"-"v4" above.
        migrator.registerMigration("v5") { db in
            try db.create(table: "copyJob_new") { t in
                t.column("id", .text).primaryKey()
                t.column("createdAt", .datetime).notNull()
                t.column("label", .text).notNull()
                t.column("state", .text).notNull().check { [
                    "scheduled", "running", "paused", "suspended", "cancelled", "failed", "completed",
                ].contains($0) }
                t.column("mode", .text).notNull()
                    .check { ["offload", "index", "verify", "mhlVerify"].contains($0) }
                t.column("sourcePath", .text).notNull()
                t.column("sourceVolumeUUID", .text)
                t.column("assetId", .text).references(AssetRecord.databaseTableName)
                t.column("bytesTotal", .integer).notNull().defaults(to: 0)
                t.column("bytesDone", .integer).notNull().defaults(to: 0)
                t.column("filesTotal", .integer).notNull().defaults(to: 0)
                t.column("filesDone", .integer).notNull().defaults(to: 0)
                t.column("startedAt", .datetime)
                t.column("finishedAt", .datetime)
                t.column("errorSummary", .text)
                t.column("hashAlgos", .text).notNull().defaults(to: "xxh64")
                t.column("verifyMode", .text).notNull().defaults(to: "standard")
                    .check { ["standard", "paranoid"].contains($0) }
                t.column("maxRetries", .integer).notNull().defaults(to: 1)
                t.column("preserveAttributes", .text).notNull().defaults(to: "datesPerms")
                    .check { ["none", "datesPerms", "full"].contains($0) }
                t.column("filterJSON", .text)
                t.column("ejectSourceWhenDone", .boolean).notNull().defaults(to: false)
            }
            try db.execute(sql: """
                INSERT INTO copyJob_new (
                    id, createdAt, label, state, mode, sourcePath, sourceVolumeUUID, assetId,
                    bytesTotal, bytesDone, filesTotal, filesDone, startedAt, finishedAt, errorSummary,
                    hashAlgos, verifyMode, maxRetries, preserveAttributes, filterJSON, ejectSourceWhenDone
                )
                SELECT
                    id, createdAt, label, state, mode, sourcePath, sourceVolumeUUID, assetId,
                    bytesTotal, bytesDone, filesTotal, filesDone, startedAt, finishedAt, errorSummary,
                    hashAlgos, verifyMode, 1, 'datesPerms', NULL, 0
                FROM copyJob
                """)
            try db.drop(table: CopyJobRecord.databaseTableName)
            try db.rename(table: "copyJob_new", to: CopyJobRecord.databaseTableName)

            try db.create(table: "copyDestination_new") { t in
                t.column("id", .text).primaryKey()
                t.column("jobId", .text).notNull()
                    .references(CopyJobRecord.databaseTableName, onDelete: .cascade)
                t.column("rootPath", .text).notNull()
                t.column("volumeUUID", .text)
                t.column("status", .text).notNull().defaults(to: "pending")
                    .check { ["pending", "completed", "failed"].contains($0) }
            }
            try db.execute(sql: """
                INSERT INTO copyDestination_new (id, jobId, rootPath, volumeUUID, status)
                SELECT id, jobId, rootPath, volumeUUID, 'pending'
                FROM copyDestination
                """)
            try db.drop(table: CopyDestinationRecord.databaseTableName)
            try db.rename(table: "copyDestination_new", to: CopyDestinationRecord.databaseTableName)
        }

        // V2-M7: offload presets. One new table only — no existing table is
        // touched, so this is a plain `create(table:)`, no rebuild needed.
        // Never touches "v1"-"v5" above.
        migrator.registerMigration("v6") { db in
            try db.create(table: PresetRecord.databaseTableName) { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull().unique()
                t.column("destinationsJSON", .text).notNull()
                t.column("labelTemplate", .text).notNull().defaults(to: "")
                t.column("subfolderTemplate", .text).notNull().defaults(to: "")
                t.column("hashAlgosCSV", .text).notNull().defaults(to: "xxh64")
                t.column("verifyMode", .text).notNull().defaults(to: "standard")
                    .check { ["standard", "paranoid"].contains($0) }
                t.column("createdAt", .datetime).notNull()
            }
        }

        // wah-copyd (M2):
        // - `copyJob.isStaging`: a job whose rows are still being inserted in
        //   batches. The queue, crash recovery and listings ignore staging
        //   jobs; `CopyEngine` deletes any left behind by a crash at startup.
        // - Indexes for the per-destination/per-state queries a 250k-file job
        //   runs (the composite primary key `(taskId, destinationId)` can't
        //   serve a lookup by `destinationId` alone; `copyTask(jobId, state)`
        //   is already covered by v1's `idx_task_job_state`).
        migrator.registerMigration("v7") { db in
            try db.alter(table: CopyJobRecord.databaseTableName) { t in
                t.add(column: "isStaging", .boolean).notNull().defaults(to: false)
            }
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS copyTaskDestination_destination_state
                    ON copyTaskDestination(destinationId, state);
                """)
        }

        // wah-copyd (M3): byte-level resume.
        // - `copyTaskCheckpoint`: one row per partially copied file.
        // - `copyTask.failureKind`: machine-readable failure reason.
        migrator.registerMigration("v8") { db in
            try db.create(table: CopyTaskCheckpointRecord.databaseTableName) { t in
                t.column("taskId", .text).primaryKey()
                    .references(CopyTaskRecord.databaseTableName, onDelete: .cascade)
                t.column("offset", .integer).notNull()
                t.column("sourceSize", .integer).notNull()
                t.column("sourceMtimeNanos", .integer).notNull()
                t.column("sourceInode", .integer).notNull()
                t.column("sourceDevice", .integer).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            try db.alter(table: CopyTaskRecord.databaseTableName) { t in
                t.add(column: "failureKind", .text)
            }
        }

        // wah-copyd (copy plans): per-task target folder under each
        // destination root.
        migrator.registerMigration("v9") { db in
            try db.alter(table: CopyTaskRecord.databaseTableName) { t in
                t.add(column: "targetBase", .text)
            }
        }

        // Rollback safety: the "minimum compatible reader" marker (see the
        // rules at the top of this file). One row, always id 1.
        migrator.registerMigration("v10") { db in
            try db.create(table: "schemaCompat") { t in
                t.column("id", .integer).primaryKey().check { $0 == 1 }
                t.column("minReaderLevel", .integer).notNull()
                t.column("setBy", .text).notNull()
            }
            try db.execute(sql: "INSERT INTO schemaCompat (id, minReaderLevel, setBy) VALUES (1, 1, 'v10')")
        }

        // wah-copyd: `copyJob.overwrite` — opt-in replacing of files that
        // already exist at a target path. Additive (NOT NULL with a DEFAULT),
        // so no reader-level bump: an older helper ignores it.
        migrator.registerMigration("v11") { db in
            try db.alter(table: CopyJobRecord.databaseTableName) { t in
                t.add(column: "overwrite", .boolean).notNull().defaults(to: false)
            }
        }

        // wah-copyd: `copyJob.frameExtensions` — the per-job image-sequence
        // extension list (the server's editable `frame` list). Additive and
        // nullable (NULL = the default list), so no reader-level bump.
        migrator.registerMigration("v12") { db in
            try db.alter(table: CopyJobRecord.databaseTableName) { t in
                t.add(column: "frameExtensions", .text)
            }
        }

        // wah-copyd: `copyTask.pathInTarget` — a target path that keeps only
        // part of the source path. Breaking: an older helper ignores it and
        // would copy a queued job's files to the wrong place.
        migrator.registerMigration("v13") { db in
            try db.alter(table: CopyTaskRecord.databaseTableName) { t in
                t.add(column: "pathInTarget", .text)
            }
            try requireReaderLevel(2, by: "v13", db)
        }

        // wah-copyd: `verifyMode` 'none' (copies that are never read back).
        // SQLite can't alter a CHECK or drop NOT NULL, so both are rebuilds:
        // - `copyJob.verifyMode`'s CHECK also accepts 'none'.
        // - `fileInstance.xxh64` is nullable: such a copy has no hash of its own.
        // Breaking: an older helper can't decode either value.
        migrator.registerMigration("v14") { db in
            try db.create(table: "copyJob_new") { t in
                t.column("id", .text).primaryKey()
                t.column("createdAt", .datetime).notNull()
                t.column("label", .text).notNull()
                t.column("state", .text).notNull().check { [
                    "scheduled", "running", "paused", "suspended", "cancelled", "failed", "completed",
                ].contains($0) }
                t.column("mode", .text).notNull()
                    .check { ["offload", "index", "verify", "mhlVerify"].contains($0) }
                t.column("sourcePath", .text).notNull()
                t.column("sourceVolumeUUID", .text)
                t.column("assetId", .text).references(AssetRecord.databaseTableName)
                t.column("bytesTotal", .integer).notNull().defaults(to: 0)
                t.column("bytesDone", .integer).notNull().defaults(to: 0)
                t.column("filesTotal", .integer).notNull().defaults(to: 0)
                t.column("filesDone", .integer).notNull().defaults(to: 0)
                t.column("startedAt", .datetime)
                t.column("finishedAt", .datetime)
                t.column("errorSummary", .text)
                t.column("hashAlgos", .text).notNull().defaults(to: "xxh64")
                t.column("verifyMode", .text).notNull().defaults(to: "standard")
                    .check { ["none", "standard", "paranoid"].contains($0) }
                t.column("maxRetries", .integer).notNull().defaults(to: 1)
                t.column("preserveAttributes", .text).notNull().defaults(to: "datesPerms")
                    .check { ["none", "datesPerms", "full"].contains($0) }
                t.column("filterJSON", .text)
                t.column("ejectSourceWhenDone", .boolean).notNull().defaults(to: false)
                t.column("isStaging", .boolean).notNull().defaults(to: false)
                t.column("overwrite", .boolean).notNull().defaults(to: false)
                t.column("frameExtensions", .text)
            }
            let jobColumns = """
                id, createdAt, label, state, mode, sourcePath, sourceVolumeUUID, assetId,
                bytesTotal, bytesDone, filesTotal, filesDone, startedAt, finishedAt, errorSummary,
                hashAlgos, verifyMode, maxRetries, preserveAttributes, filterJSON, ejectSourceWhenDone,
                isStaging, overwrite, frameExtensions
                """
            try db.execute(sql: "INSERT INTO copyJob_new (\(jobColumns)) SELECT \(jobColumns) FROM copyJob")
            try db.drop(table: CopyJobRecord.databaseTableName)
            try db.rename(table: "copyJob_new", to: CopyJobRecord.databaseTableName)

            try db.create(table: "fileInstance_new") { t in
                t.column("id", .text).primaryKey()
                t.column("fileId", .text).notNull()
                    .references(FileRecord.databaseTableName, onDelete: .cascade)
                t.column("rootPath", .text).notNull()
                t.column("absolutePath", .text).notNull()
                t.column("xxh64", .text)
                t.column("verifiedAt", .datetime)
                t.column("status", .text).notNull()
                    .check { ["written", "verified", "failed"].contains($0) }
                t.column("extraHashes", .text)
            }
            let instanceColumns = "id, fileId, rootPath, absolutePath, xxh64, verifiedAt, status, extraHashes"
            try db.execute(sql: """
                INSERT INTO fileInstance_new (\(instanceColumns)) SELECT \(instanceColumns) FROM fileInstance
                """)
            try db.drop(table: FileInstanceRecord.databaseTableName)
            try db.rename(table: "fileInstance_new", to: FileInstanceRecord.databaseTableName)
            try db.create(index: "idx_instance_file", on: FileInstanceRecord.databaseTableName, columns: ["fileId"])
            try requireReaderLevel(3, by: "v14", db)
        }

        // wah-copyd: `copyTaskDestination.targetBase`/`pathInTarget` — each
        // destination can have its own path for a file, or not get it at all.
        // Breaking: an older helper would copy a queued job's files to the
        // first destination's path everywhere.
        migrator.registerMigration("v15") { db in
            try db.alter(table: CopyTaskDestinationRecord.databaseTableName) { t in
                t.add(column: "targetBase", .text)
                t.add(column: "pathInTarget", .text)
            }
            try db.execute(sql: """
                UPDATE copyTaskDestination SET (targetBase, pathInTarget) =
                    (SELECT t.targetBase, t.pathInTarget FROM copyTask t WHERE t.id = taskId)
                WHERE taskId IN (SELECT id FROM copyTask WHERE targetBase IS NOT NULL OR pathInTarget IS NOT NULL)
                """)
            try requireReaderLevel(4, by: "v15", db)
        }

        return migrator
    }
}
