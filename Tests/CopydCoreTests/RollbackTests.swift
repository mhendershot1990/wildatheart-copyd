import CopyEngineKit
import CopydCore
import Foundation
import GRDB
import LibraryKit
import XCTest

/// Launcher rollbacks: an older helper starting on a store that a newer
/// helper already migrated. Both paths must leave the durable job queue and
/// the server-bound event spool intact.
final class RollbackTests: XCTestCase {
    private var fixture: CopydFixture!

    override func setUpWithError() throws {
        fixture = try CopydFixture()
    }

    override func tearDown() {
        fixture.cleanup()
    }

    private var dbPath: String { fixture.home.libraryURL.appendingPathComponent("library.sqlite").path }

    /// Runs this helper once to queue a job (`start: false`) — which also
    /// spools its `job.accepted` event — then closes the store. Returns the
    /// queued job's id.
    private func queueJobAndClose() async throws -> String {
        let collector = LineCollector()
        let server = try CopydServer.open(home: fixture.home, out: collector.writer)
        try await server.startup(watchVolumes: false)
        let created = try await server.request(collector, id: "q", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")],
            "label": "Queued before rollback", "externalRef": "offload-queued", "start": false,
        ])
        XCTAssertEqual(created.result["state"] as? String, "scheduled")
        try server.bundle.dbPool.close()  // the "newer helper" process exits
        return try XCTUnwrap(created.result["jobId"] as? String)
    }

    /// Plays the part of a newer helper's migration.
    private func applyFutureMigration(_ sql: String) throws {
        let pool = try DatabasePool(path: dbPath)
        try pool.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99_future')")
            try db.execute(sql: sql)
        }
        try pool.close()
    }

    private func files(in dir: URL, excluding suffix: String = "\u{0}") throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where !name.hasSuffix(suffix) {
            let url = dir.appendingPathComponent(name)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            files[name] = try Data(contentsOf: url)
        }
        return files
    }

    func testAdditiveNewerSchemaStartsKeepsQueueAndRunsJobs() async throws {
        let queuedId = try await queueJobAndClose()
        try applyFutureMigration("""
            ALTER TABLE copyJob ADD COLUMN futurePriority INTEGER;
            ALTER TABLE copyTask ADD COLUMN futureNote TEXT DEFAULT 'n/a';
            CREATE TABLE futureThing (id TEXT PRIMARY KEY);
            INSERT INTO futureThing (id) VALUES ('keep-me');
            """)
        let spoolBefore = try files(in: fixture.home.spool)
        XCTAssertFalse(spoolBefore.isEmpty)

        let collector = LineCollector()
        let server = try CopydServer.open(home: fixture.home, out: collector.writer)
        try await server.startup(watchVolumes: false)
        let ready = try XCTUnwrap(collector.events("ready").first)
        XCTAssertEqual(ready["requeuedJobIds"] as? [String], [queuedId], "the queued job must survive")
        let queuedDone = try await collector.waitFor {
            $0["event"] as? String == "jobCompleted" && $0["jobId"] as? String == queuedId
        }
        XCTAssertEqual(queuedDone["state"] as? String, "completed")
        XCTAssertEqual(queuedDone["externalRef"] as? String, "offload-queued")

        // A brand new job too.
        let started = try await server.request(collector, id: "n", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("shuttle")], "label": "After rollback",
        ])
        XCTAssertTrue(started.ok, "\(started)")
        let newId = try XCTUnwrap(started.result["jobId"] as? String)
        let newDone = try await collector.waitFor {
            $0["event"] as? String == "jobCompleted" && $0["jobId"] as? String == newId
        }
        XCTAssertEqual(newDone["state"] as? String, "completed")

        // Spool files written before the rollback are still there, unchanged
        // (the launcher, not the helper, deletes them once sent).
        let spoolAfter = try files(in: fixture.home.spool)
        for (name, data) in spoolBefore {
            XCTAssertEqual(spoolAfter[name], data, "spool file \(name) must be untouched")
        }
        XCTAssertGreaterThan(spoolAfter.count, spoolBefore.count, "new events are still spooled")

        // The newer helper's additions are left alone.
        try await server.bundle.dbPool.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT id FROM futureThing"), "keep-me")
            XCTAssertTrue(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations").contains("v99_future"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM copyTask WHERE futureNote = 'n/a'"), 8)
        }
    }

    func testBreakingNewerSchemaRefusesWithFatalAndTouchesNothing() async throws {
        let queuedId = try await queueJobAndClose()
        try applyFutureMigration("""
            ALTER TABLE copyTask RENAME COLUMN targetBase TO targetFolder;
            UPDATE schemaCompat SET minReaderLevel = 2, setBy = 'v99_future' WHERE id = 1;
            """)
        // `-shm` is SQLite's shared-memory index: readers update it, it holds no data.
        let libraryBefore = try files(in: fixture.home.libraryURL, excluding: "-shm")
        let spoolBefore = try files(in: fixture.home.spool)
        XCTAssertNotNil(libraryBefore["library.sqlite"])
        XCTAssertFalse(spoolBefore.isEmpty)

        var thrown: Error?
        do {
            _ = try CopydServer.open(home: fixture.home, out: LineCollector().writer)
            XCTFail("an older helper must refuse a store with a breaking newer migration")
        } catch {
            thrown = error
        }
        let fatal = CopydFatal.openFailed(home: fixture.home, error: try XCTUnwrap(thrown))
        XCTAssertEqual(fatal["event"] as? String, "fatal")
        XCTAssertEqual(fatal["code"] as? String, "store_newer_than_helper")
        XCTAssertEqual(fatal["storeMinReaderLevel"] as? Int, 2)
        XCTAssertEqual(fatal["helperReaderLevel"] as? Int, LibraryBundle.schemaReaderLevel)
        XCTAssertEqual(fatal["helperVersion"] as? String, CopydVersion.current)
        XCTAssertEqual(fatal["unknownMigrations"] as? [String], ["v99_future"])
        let message = try XCTUnwrap(fatal["message"] as? String)
        XCTAssertTrue(message.contains("level 2") && message.contains("level 1"), message)
        XCTAssertTrue(message.contains(CopydVersion.current), message)

        XCTAssertEqual(try files(in: fixture.home.libraryURL, excluding: "-shm"), libraryBefore,
                       "the store must be byte-identical")
        XCTAssertEqual(try files(in: fixture.home.spool), spoolBefore, "the spool must be untouched")

        // The queued job is still there for the newer helper.
        let pool = try DatabasePool(path: dbPath)
        let state = try await pool.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM copyJob WHERE id = ?", arguments: [queuedId])
        }
        XCTAssertEqual(state, "scheduled")
        try pool.close()
    }

    func testOtherOpenFailuresUseStateUnavailable() {
        let fatal = CopydFatal.openFailed(home: fixture.home, error: CopydError.failed("disk gone"))
        XCTAssertEqual(fatal["code"] as? String, "state_unavailable")
        XCTAssertEqual(CopydFatal.startupFailed(error: CopydError.failed("x"))["code"] as? String, "startup_failed")
    }
}
