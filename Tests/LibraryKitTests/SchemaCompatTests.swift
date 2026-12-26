import XCTest
import GRDB
@testable import LibraryKit

/// Rollbacks: an older helper opening a store a newer helper migrated.
final class SchemaCompatTests: XCTestCase {
    private func makeBundleURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("offloadlib")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Documents what GRDB 7.8 does on its own: a `grdb_migrations` row this
    /// binary doesn't know is ignored. `migrate` neither throws nor touches the
    /// extra column/table — it just finds nothing to run. (If a GRDB upgrade
    /// changes that, this test tells us before a rollback does.)
    func testGRDBSilentlyIgnoresUnknownAppliedMigrations() throws {
        let url = makeBundleURL()
        let bundle = try LibraryBundle.create(at: url)
        try bundle.dbPool.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99_future')")
            try db.execute(sql: "ALTER TABLE copyTask ADD COLUMN futureNote TEXT")
            try db.execute(sql: "CREATE TABLE futureThing (id TEXT PRIMARY KEY)")
        }
        let migrator = Migrations.makeMigrator()
        try bundle.dbPool.read { db in
            XCTAssertTrue(try migrator.hasBeenSuperseded(db))
            XCTAssertTrue(try migrator.appliedIdentifiers(db).contains("v99_future"))
            XCTAssertFalse(try migrator.appliedMigrations(db).contains("v99_future"), "only known ids are listed")
        }
        XCTAssertNoThrow(try migrator.migrate(bundle.dbPool))
        try bundle.dbPool.read { db in
            XCTAssertTrue(try db.tableExists("futureThing"))
            XCTAssertTrue(try db.columns(in: "copyTask").contains { $0.name == "futureNote" })
            XCTAssertTrue(try migrator.appliedIdentifiers(db).contains("v99_future"))
        }
    }

    // MARK: - Policy

    /// Every regular file in the bundle, by name, except `library.sqlite-shm`:
    /// SQLite's shared-memory WAL index, which any reader (even read-only)
    /// updates and which holds no data — it is rebuilt from the WAL.
    private func snapshot(_ dir: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where !name.hasSuffix("-shm") {
            let file = dir.appendingPathComponent(name)
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            files[name] = try Data(contentsOf: file)
        }
        return files
    }

    private func marker(_ pool: DatabasePool) throws -> (Int, String)? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT minReaderLevel, setBy FROM schemaCompat WHERE id = 1")
                .map { ($0["minReaderLevel"], $0["setBy"]) }
        }
    }

    func testFreshStoreRecordsTheReaderLevel() throws {
        let bundle = try LibraryBundle.create(at: makeBundleURL())
        let marker = try XCTUnwrap(try marker(bundle.dbPool))
        XCTAssertEqual(marker.0, 3)
        XCTAssertEqual(marker.1, "v14")
        XCTAssertEqual(LibraryBundle.schemaReaderLevel, 3)
    }

    /// The normal upgrade path: a v9 store (no marker yet) with a job in it
    /// opens, gains the marker, and keeps its rows.
    func testV9StoreUpgradesAndKeepsJobs() throws {
        let url = makeBundleURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.appendingPathComponent("library.sqlite").path)
        try Migrations.makeMigrator().migrate(pool, upTo: "v9")
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO copyJob (id, createdAt, label, state, mode, sourcePath)
                VALUES ('job-1', '2026-01-01 00:00:00.000', 'A001', 'scheduled', 'offload', '/Volumes/A001')
                """)
        }
        try pool.close()

        let bundle = try LibraryBundle.open(url: url)
        XCTAssertEqual(try marker(bundle.dbPool)?.0, 3)
        let job = try bundle.dbPool.read { db in try CopyJobRecord.fetchOne(db, key: "job-1") }
        XCTAssertEqual(job?.state, .scheduled)
        XCTAssertEqual(job?.label, "A001")
        try bundle.dbPool.read { db in
            XCTAssertFalse(try Migrations.makeMigrator().hasBeenSuperseded(db))
            XCTAssertEqual(try Migrations.makeMigrator().appliedMigrations(db).last, "v14")
        }
    }

    /// "v14" rebuilds `copyJob` and `fileInstance`: every row and its children
    /// stay, and a job that isn't verified can now be stored.
    func testV14KeepsRowsAndAcceptsVerifyModeNone() throws {
        let url = makeBundleURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.appendingPathComponent("library.sqlite").path)
        try Migrations.makeMigrator().migrate(pool, upTo: "v13")
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO folder (id, name) VALUES ('root', 'Library');
                INSERT INTO asset (id, folderId, name, kind, originPath, registeredAt, registrationMode)
                VALUES ('a', 'root', 'A001', 'folder', '/A001', '2026-01-01 00:00:00.000', 'offload');
                INSERT INTO file (id, assetId, relativePath, fileName, ext, sizeBytes, mediaKind)
                VALUES ('f', 'a', 'x.mov', 'x.mov', 'mov', 1, 'video');
                INSERT INTO fileInstance (id, fileId, rootPath, absolutePath, xxh64, status, extraHashes)
                VALUES ('i', 'f', '/d', '/d/x.mov', 'abc', 'verified', '{"md5":"m"}');
                INSERT INTO copyJob (id, createdAt, label, state, mode, sourcePath, assetId, verifyMode, maxRetries,
                                     overwrite, frameExtensions)
                VALUES ('j', '2026-01-01 00:00:00.000', 'A001', 'completed', 'offload', '/A001', 'a', 'paranoid', 4, 1, 'exr');
                INSERT INTO copyDestination (id, jobId, rootPath, status) VALUES ('d', 'j', '/d', 'completed');
                """)
        }
        try pool.close()

        try LibraryBundle.open(url: url).dbPool.write { db in
            var job = try XCTUnwrap(try CopyJobRecord.fetchOne(db, key: "j"))
            XCTAssertEqual(job.verifyMode, .paranoid)
            XCTAssertEqual(job.maxRetries, 4)
            XCTAssertTrue(job.overwrite)
            XCTAssertEqual(job.frameExtensions, "exr")
            XCTAssertEqual(try CopyDestinationRecord.fetchOne(db, key: "d")?.jobId, "j")
            var copy = try XCTUnwrap(try FileInstanceRecord.fetchOne(db, key: "i"))
            XCTAssertEqual(copy.xxh64, "abc")
            XCTAssertEqual(copy.extraHashes, #"{"md5":"m"}"#)

            job.verifyMode = .none
            try job.update(db)
            copy.xxh64 = nil
            copy.status = .written
            try copy.update(db)
        }
    }

    func testAdditiveFutureMigrationOpensAndIsLeftAlone() throws {
        let url = makeBundleURL()
        let created = try LibraryBundle.create(at: url)
        try created.dbPool.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99_future')")
            try db.execute(sql: "ALTER TABLE copyJob ADD COLUMN futureNote TEXT")
            try db.execute(sql: "CREATE TABLE futureThing (id TEXT PRIMARY KEY)")
            try db.execute(sql: "INSERT INTO futureThing (id) VALUES ('keep-me')")
        }
        try created.dbPool.close()

        let bundle = try LibraryBundle.open(url: url)
        try bundle.dbPool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT id FROM futureThing"), "keep-me")
            XCTAssertTrue(try db.columns(in: "copyJob").contains { $0.name == "futureNote" })
            XCTAssertTrue(try Migrations.makeMigrator().appliedIdentifiers(db).contains("v99_future"))
        }
    }

    func testBreakingFutureMigrationRefusesWithoutTouchingTheStore() throws {
        let url = makeBundleURL()
        let created = try LibraryBundle.create(at: url)
        try created.dbPool.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99_future')")
            try db.execute(sql: "ALTER TABLE copyTask RENAME COLUMN targetBase TO targetFolder")
            try Migrations.requireReaderLevel(4, by: "v99_future", db)
        }
        try created.dbPool.close()
        let before = try snapshot(url)
        XCTAssertNotNil(before["library.sqlite"])

        XCTAssertThrowsError(try LibraryBundle.open(url: url)) { error in
            XCTAssertEqual(error as? LibraryError, .storeNewerThanHelper(
                storeMinReaderLevel: 4, setBy: "v99_future", helperReaderLevel: 3, unknownMigrations: ["v99_future"]
            ))
        }
        XCTAssertEqual(try snapshot(url), before, "the bundle must be byte-identical after a refused open")
    }

    func testRequireReaderLevelNeverLowers() throws {
        let bundle = try LibraryBundle.create(at: makeBundleURL())
        try bundle.dbPool.write { db in
            try Migrations.requireReaderLevel(4, by: "v98", db)
            try Migrations.requireReaderLevel(3, by: "v99", db)
        }
        let marker = try XCTUnwrap(try marker(bundle.dbPool))
        XCTAssertEqual(marker.0, 4)
        XCTAssertEqual(marker.1, "v98")
    }
}
