import CopyEngineKit
import CopydCore
import Foundation
import GRDB
import LibraryKit
import XCTest

final class CopydServerTests: XCTestCase {
    private var fixture: CopydFixture!

    override func setUpWithError() throws {
        fixture = try CopydFixture()
    }

    override func tearDown() {
        fixture.cleanup()
    }

    private func openServer(_ collector: LineCollector, config: CopyEngineConfig = CopyEngineConfig()) async throws -> CopydServer {
        let server = try CopydServer.open(home: fixture.home, out: collector.writer, config: config)
        try await server.startup(watchVolumes: false)
        return server
    }

    private func spoolTypes() throws -> [String] {
        try EventSpool(directory: fixture.home.spool).pending().map { url in
            let object = try JSONLine.decode(String(contentsOf: url, encoding: .utf8))
            return object["type"] as? String ?? "?"
        }
    }

    // MARK: - Protocol basics

    func testHelloUnknownCommandAndBadJSON() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        XCTAssertEqual(collector.events("ready").first?["protocol"] as? String, "wah-copyd/1")

        let hello = try await server.request(collector, id: "h", cmd: "hello")
        XCTAssertTrue(hello.ok)
        XCTAssertEqual(hello.result["protocol"] as? String, CopydVersion.protocolVersion)

        let unknown = try await server.request(collector, id: "u", cmd: "frobnicate")
        XCTAssertFalse(unknown.ok)
        XCTAssertEqual((unknown["error"] as? JSONObject)?["code"] as? String, "unknown_command")

        await server.handle(line: "not json")
        let bad = try await collector.waitFor { ($0["error"] as? JSONObject)?["code"] as? String == "bad_request" }
        XCTAssertTrue(bad["id"] is NSNull)

        let missing = try await server.request(collector, id: "m", cmd: "startJob", params: ["label": "x"])
        XCTAssertEqual((missing["error"] as? JSONObject)?["code"] as? String, "bad_request")
    }

    // MARK: - Scan

    func testScanWritesManifestAndReturnsOnlySummary() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let response = try await server.request(collector, id: "s", cmd: "scan", params: ["source": fixture.card.path])
        let result = response.result
        XCTAssertEqual(result["fileCount"] as? Int, 4)
        XCTAssertEqual(result["vendor"] as? String, "red")
        XCTAssertEqual(result["clipCount"] as? Int, 1)
        XCTAssertNil(result["files"], "the file list must stay on disk, not go over the pipe")

        let manifest = try String(contentsOfFile: try XCTUnwrap(result["manifestPath"] as? String), encoding: .utf8)
        let lines = try manifest.split(separator: "\n").map { try JSONLine.decode(String($0)) }
        XCTAssertEqual(lines.first?["schema"] as? String, CopydVersion.manifestSchema)
        XCTAssertEqual(lines.count, 1 + 4 + 1)
        XCTAssertEqual(lines[1]["path"] as? String, "A001_C001.RDC/A001_C001.RMD")
        XCTAssertEqual(lines[2]["clip"] as? String, "A001_C001")
    }

    func testGroupSortsAScanIntoClips() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let scan = try await server.request(collector, id: "s", cmd: "scan", params: ["source": fixture.card.path])
        let manifest = try XCTUnwrap(scan.result["manifestPath"] as? String)
        let grouped = try await server.request(collector, id: "g", cmd: "group", params: ["manifestPath": manifest])
        XCTAssertEqual(grouped.result["formats"] as? [String], ["red"])
        let text = try String(contentsOfFile: try XCTUnwrap(grouped.result["clipsPath"] as? String), encoding: .utf8)
        let lines = try text.split(separator: "\n").map { try JSONLine.decode(String($0)) }
        XCTAssertEqual(lines.first?["schema"] as? String, CopydVersion.clipsSchema)
        let clip = try XCTUnwrap(lines.first { $0["name"] as? String == "A001_C001" })
        let files = try XCTUnwrap(clip["files"] as? [JSONObject])
        XCTAssertEqual(files.first?["role"] as? String, "sidecar", "the .RMD")
        XCTAssertTrue(files.allSatisfy { ($0["size"] as? Int ?? 0) > 0 })
        XCTAssertNotNil(lines.last?["cardFiles"])
    }

    /// Neither a scan nor a copy may go ahead without the files in a folder it can't open.
    func testUnreadableFolderFailsScanAndStartJob() async throws {
        let fm = FileManager.default
        let locked = fixture.card.appendingPathComponent("LOCKED", isDirectory: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let collector = LineCollector()
        let server = try await openServer(collector)

        let scan = try await server.request(collector, id: "s", cmd: "scan", params: ["source": fixture.card.path])
        XCTAssertFalse(scan.ok)
        let message = (scan["error"] as? JSONObject)?["message"] as? String ?? ""
        XCTAssertTrue(message.contains(locked.path), message)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: fixture.home.manifests.path), [], "no partial manifest left behind")

        let start = try await server.request(collector, id: "j", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.root.appendingPathComponent("out").path], "label": "A001",
        ])
        XCTAssertFalse(start.ok)
    }

    // MARK: - Offload end to end

    func testOffloadCompletesWritesTransferLogAndSpools() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path,
            "destinations": [fixture.destination("nas"), fixture.destination("shuttle")],
            "label": "A001",
            "externalRef": "offload-uuid-1",
            "metadata": ["roll": "A001"],
            "hashAlgos": ["md5"],
        ])
        XCTAssertTrue(started.ok, "\(started)")
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        XCTAssertEqual((started.result["destinations"] as? [JSONObject])?.count, 2)

        let completed = try await collector.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(completed["state"] as? String, "completed")
        XCTAssertEqual(completed["externalRef"] as? String, "offload-uuid-1")
        XCTAssertEqual((completed["metadata"] as? JSONObject)?["roll"] as? String, "A001")

        // Every file reached both destinations, and progress was reported.
        for dest in ["nas", "shuttle"] {
            let copied = fixture.root.appendingPathComponent("\(dest)/A001/A001_C001.RDC/A001_C001_002.R3D")
            XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))
        }
        XCTAssertEqual(collector.events("fileFinished").count, 4)
        let lastProgress = try XCTUnwrap(collector.events("progress").last)
        XCTAssertEqual(lastProgress["filesDone"] as? Int, 4)

        // Transfer log: header, one line per file with both destinations verified, footer.
        let logPath = try XCTUnwrap(completed["transferLogPath"] as? String)
        let lines = try String(contentsOfFile: logPath, encoding: .utf8)
            .split(separator: "\n").map { try JSONLine.decode(String($0)) }
        XCTAssertEqual(lines.first?["schema"] as? String, "wah-transfer-log/1")
        XCTAssertEqual(lines.first?["externalRef"] as? String, "offload-uuid-1")
        XCTAssertEqual(lines.count, 6)
        for fileLine in lines[1...4] {
            XCTAssertEqual(fileLine["state"] as? String, "done")
            let source = try XCTUnwrap(fileLine["source"] as? JSONObject)
            XCTAssertNotNil(source["xxh64"])
            XCTAssertNotNil(source["md5"])
            let dests = try XCTUnwrap(fileLine["destinations"] as? [String: JSONObject])
            XCTAssertEqual(dests.count, 2)
            XCTAssertTrue(dests.values.allSatisfy { $0["state"] as? String == "verified" && $0["xxh64"] as? String == source["xxh64"] as? String })
        }
        XCTAssertEqual((lines.last?["summary"] as? JSONObject)?["done"] as? Int, 4)

        // The metadata probe runs after the transfer log; its file is spooled last.
        try await collector.waitFor { $0["event"] as? String == "metadataReady" }
        XCTAssertEqual(try spoolTypes(), ["job.accepted", "job.state", "job.completed", "metadata.ready"])

        let detail = try await server.request(collector, id: "2", cmd: "job", params: ["jobId": jobId])
        XCTAssertEqual(detail.result["filesDone"] as? Int, 4)
    }

    // MARK: - Verify mode `none`

    private func logFiles(_ completed: JSONObject) throws -> [JSONObject] {
        try String(contentsOfFile: try XCTUnwrap(completed["transferLogPath"] as? String), encoding: .utf8)
            .split(separator: "\n").map { try JSONLine.decode(String($0)) }.filter { $0["path"] != nil }
    }

    /// Nothing about a `none` job may say "verified"; the `verify` command then
    /// reads the copies back, and only that verifies them.
    func testVerifyModeNoneNeverReportsVerified() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001",
            "hashAlgos": ["md5"], "verifyMode": "none", "reports": ["csv", "ale"],
        ])
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        let completed = try await collector.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(completed["state"] as? String, "completed")
        XCTAssertEqual((completed["destinations"] as? [JSONObject])?.first?["status"] as? String, "completed")

        let files = try logFiles(completed)
        XCTAssertEqual(files.count, 4)
        for file in files {
            XCTAssertEqual(file["state"] as? String, "done")
            XCTAssertEqual(Set((file["source"] as? JSONObject ?? [:]).keys), ["xxh64", "md5"])
            let copy = try XCTUnwrap((file["destinations"] as? [String: JSONObject])?.values.first)
            XCTAssertEqual(copy["state"] as? String, "written")
            XCTAssertNil(copy["xxh64"], "no hash: it was never read back")
        }
        for event in collector.events("fileFinished") {
            XCTAssertEqual(event["success"] as? Bool, true)
            let copy = try XCTUnwrap((event["destinations"] as? [JSONObject])?.first)
            XCTAssertEqual(copy["verified"] as? Bool, false)
            XCTAssertNil(copy["error"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination("nas") + "/ascmhl"))

        let ready = try await collector.waitFor { $0["event"] as? String == "reportsReady" }
        for report in try XCTUnwrap(ready["reports"] as? [JSONObject]) {
            let text = try String(contentsOfFile: try XCTUnwrap(report["path"] as? String), encoding: .utf8)
            XCTAssertTrue(text.contains(report["format"] as? String == "csv" ? ",0,written," : "Copied, not verified"), text)
        }

        func copies() async throws -> [FileInstanceRecord] {
            try await server.bundle.dbPool.read { db in try FileInstanceRecord.fetchAll(db) }
        }
        var rows = try await copies()
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows.allSatisfy { $0.status == .written && $0.xxh64 == nil && $0.verifiedAt == nil })

        let verify = try await server.request(collector, id: "2", cmd: "verify", params: ["jobId": jobId])
        try await collector.waitFor {
            $0["event"] as? String == "jobCompleted" && $0["jobId"] as? String == verify.result["jobId"] as? String
        }
        rows = try await copies()
        XCTAssertTrue(rows.allSatisfy { $0.status == .verified && $0.xxh64 != nil && $0.verifiedAt != nil })
    }

    /// A short copy fails and is removed; `retry` copies only that file again.
    func testVerifyModeNoneFailsOnWrongSizeAndRetries() async throws {
        let failOnce = FailOnce(matching: "A001_C001_002.R3D")
        var config = CopyEngineConfig()
        config.preVerifyHook = { if failOnce.shouldFail($0) { truncate($0.path, 100) } }
        let collector = LineCollector()
        let server = try await openServer(collector, config: config)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001",
            "verifyMode": "none", "maxRetries": 1,
        ])
        let failed = try await collector.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(failed["state"] as? String, "failed")
        let bad = try XCTUnwrap(try logFiles(failed).first { $0["state"] as? String == "failed" })
        XCTAssertEqual(bad["failureKind"] as? String, "destination")
        XCTAssertTrue((bad["error"] as? String ?? "").contains("size mismatch (expected 200002 bytes, found 100 bytes)"))
        let copy = fixture.destination("nas") + "/A001_C001.RDC/A001_C001_002.R3D"
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy))

        let before = collector.events("fileFinished").count
        _ = try await server.request(collector, id: "2", cmd: "retry", params: ["jobId": started.result["jobId"] ?? ""])
        try await collector.waitFor { $0["event"] as? String == "jobCompleted" && $0["state"] as? String == "completed" }
        XCTAssertEqual(collector.events("fileFinished").dropFirst(before).compactMap { $0["path"] as? String },
                       ["A001_C001.RDC/A001_C001_002.R3D"])
        XCTAssertTrue(FileManager.default.contentsEqual(
            atPath: fixture.card.path + "/A001_C001.RDC/A001_C001_002.R3D", andPath: copy))
    }

    // MARK: - Durable queue

    func testScheduledJobSurvivesRestart() async throws {
        let first = LineCollector()
        var server: CopydServer? = try await openServer(first)
        let created = try await server!.request(first, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")],
            "label": "A001", "start": false,
        ])
        let jobId = try XCTUnwrap(created.result["jobId"] as? String)
        XCTAssertEqual(created.result["state"] as? String, "scheduled")
        server = nil  // "process exits" with the job still queued

        let second = LineCollector()
        let restarted = try await openServer(second)
        let ready = try XCTUnwrap(second.events("ready").first)
        XCTAssertEqual(ready["requeuedJobIds"] as? [String], [jobId])
        let done = try await second.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(done["state"] as? String, "completed")
        _ = restarted
    }

    // MARK: - Retry / rerun

    func testRetryRecoversAFailedJobAndOnlyRecopiesFailures() async throws {
        let failOnce = FailOnce(matching: "A001_C001_002.R3D")
        var config = CopyEngineConfig()
        config.destinationWriteFailureHook = { failOnce.shouldFail($0) }
        let collector = LineCollector()
        let server = try await openServer(collector, config: config)

        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")],
            "label": "A001", "maxRetries": 1,
        ])
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        let failed = try await collector.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(failed["state"] as? String, "failed")
        XCTAssertTrue(try spoolTypes().contains("file.failed"))

        let finishedBefore = collector.events("fileFinished").count
        let retried = try await server.request(collector, id: "2", cmd: "retry", params: ["jobId": jobId])
        XCTAssertTrue(retried.ok, "\(retried)")
        try await collector.waitFor { $0["event"] as? String == "jobCompleted" && $0["state"] as? String == "completed" }
        let retriedFiles = collector.events("fileFinished").dropFirst(finishedBefore).compactMap { $0["path"] as? String }
        XCTAssertEqual(retriedFiles, ["A001_C001.RDC/A001_C001_002.R3D"])
    }

    func testRerunKeepsOriginalSettings() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")],
            "label": "A001", "hashAlgos": ["sha256", "c4"], "verifyMode": "paranoid", "maxRetries": 3,
            "preserveAttributes": "full", "filter": ["exclude": ["*.RMD"]], "externalRef": "off-1",
        ])
        let originalId = try XCTUnwrap(started.result["jobId"] as? String)
        try await collector.waitFor { $0["event"] as? String == "jobCompleted" && $0["jobId"] as? String == originalId }

        let rerun = try await server.request(collector, id: "2", cmd: "rerun", params: ["jobId": originalId, "start": false])
        let result = rerun.result
        XCTAssertNotEqual(result["jobId"] as? String, originalId)
        XCTAssertEqual(result["hashAlgos"] as? [String], ["xxh64", "sha256", "c4"])
        XCTAssertEqual(result["verifyMode"] as? String, "paranoid")
        XCTAssertEqual(result["maxRetries"] as? Int, 3)
        XCTAssertEqual(result["filesTotal"] as? Int, 3, "the *.RMD exclude filter must carry over")
        XCTAssertEqual(result["externalRef"] as? String, "off-1")
        XCTAssertEqual(result["overwrite"] as? Bool, false)
    }

    /// `frameExtensions` (the server's editable frame list) decides which
    /// files form image sequences in `scan` and `startJob`, is stored with
    /// the job, and carries over to a re-run.
    func testFrameExtensionsReachScanJobAndRerun() async throws {
        let frames = fixture.card.appendingPathComponent("SCANS", isDirectory: true)
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        for index in 1...3 {
            try Data("frame \(index)".utf8).write(to: frames.appendingPathComponent("plate.000\(index).jpg"))
        }
        let collector = LineCollector()
        let server = try await openServer(collector)
        let plain = try await server.request(collector, id: "s1", cmd: "scan", params: ["source": fixture.card.path])
        XCTAssertEqual(plain.result["clipCount"] as? Int, 1, "default list: jpg doesn't group, only the RED clip")
        let custom = try await server.request(collector, id: "s2", cmd: "scan", params: [
            "source": fixture.card.path, "frameExtensions": [".JPG", "exr"],
        ])
        XCTAssertEqual(custom.result["clipCount"] as? Int, 2)

        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001",
            "frameExtensions": ["JPG", ".exr"], "start": false,
        ])
        XCTAssertEqual(started.result["frameExtensions"] as? [String], ["exr", "jpg"])
        let originalId = try XCTUnwrap(started.result["jobId"] as? String)
        let rerun = try await server.request(collector, id: "2", cmd: "rerun", params: ["jobId": originalId, "start": false])
        XCTAssertEqual(rerun.result["frameExtensions"] as? [String], ["exr", "jpg"])
        let sequences = try await server.bundle.dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip WHERE clipType = ?", arguments: [ClipType.imageSequence.rawValue])
        }
        XCTAssertEqual(sequences, 2, "the job and its re-run both group the jpg frames")

        let defaulted = try await server.request(collector, id: "3", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas2")], "label": "A001", "start": false,
        ])
        XCTAssertTrue(defaulted.result["frameExtensions"] is NSNull, "no list sent: the default, stored as null")
    }

    /// `overwrite` is off unless asked for: a second job into the same
    /// destination is refused per file (`target_exists`), with it the copies
    /// are replaced.
    func testStartJobOverwriteOption() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let params: JSONObject = ["source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001"]
        func run(_ id: String, _ extra: JSONObject) async throws -> (accepted: JSONObject, finished: [JSONObject]) {
            let started = try await server.request(collector, id: id, cmd: "startJob", params: params.merging(extra) { $1 })
            let jobId = try XCTUnwrap(started.result["jobId"] as? String)
            try await collector.waitFor {
                ["jobCompleted", "jobFailed"].contains($0["event"] as? String) && $0["jobId"] as? String == jobId
            }
            return (started.result, collector.events("fileFinished").filter { $0["jobId"] as? String == jobId })
        }

        let first = try await run("1", [:])
        XCTAssertEqual(first.accepted["overwrite"] as? Bool, false)
        let refused = try await run("2", [:])
        XCTAssertFalse(refused.finished.isEmpty)
        XCTAssertTrue(refused.finished.allSatisfy { $0["failureKind"] as? String == "target_exists" })
        let replaced = try await run("3", ["overwrite": true])
        XCTAssertEqual(replaced.accepted["overwrite"] as? Bool, true)
        XCTAssertFalse(replaced.finished.isEmpty)
        XCTAssertTrue(replaced.finished.allSatisfy { $0["success"] as? Bool == true })
    }

    // MARK: - Pause / resume

    func testPauseThenResumeCompletes() async throws {
        let gate = ChunkGate()
        var config = CopyEngineConfig(chunkSize: 4096, maxConcurrentFiles: 1)
        config.onChunk = { gate.wait() }
        let collector = LineCollector()
        let server = try await openServer(collector, config: config)

        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001",
        ])
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        try await collector.waitFor { $0["event"] as? String == "jobState" && $0["state"] as? String == "running" }

        async let paused = server.request(collector, id: "p", cmd: "pause", params: ["jobId": jobId])
        try await Task.sleep(nanoseconds: 50_000_000)
        gate.open()
        let pauseResponse = try await paused
        XCTAssertEqual(pauseResponse.result["state"] as? String, "paused")
        XCTAssertTrue(try spoolTypes().contains("job.state"))

        let resumed = try await server.request(collector, id: "r", cmd: "resume", params: ["jobId": jobId])
        XCTAssertTrue(resumed.ok)
        let done = try await collector.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(done["state"] as? String, "completed")
        XCTAssertEqual(done["filesDone"] as? Int, 4)
    }
}

/// Fails the first destination write whose path ends with `suffix`.
final class FailOnce: @unchecked Sendable {
    private let lock = NSLock()
    private let suffix: String
    private var fired = false

    init(matching suffix: String) {
        self.suffix = suffix
    }

    func shouldFail(_ url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired, url.path.hasSuffix(suffix) else { return false }
        fired = true
        return true
    }
}

/// Blocks copy threads at chunk boundaries until opened (so a pause lands mid-job).
final class ChunkGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false

    func wait() {
        condition.lock()
        while !isOpen { condition.wait() }
        condition.unlock()
    }

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }
}

// MARK: - Copy plans through wah-copyd

final class CopydPlanTests: XCTestCase {
    private var fixture: CopydFixture!

    override func setUpWithError() throws {
        fixture = try CopydFixture()
    }

    override func tearDown() {
        fixture.cleanup()
    }

    private func writePlan(_ lines: [JSONObject]) throws -> String {
        let url = fixture.root.appendingPathComponent("plan-\(UUID().uuidString).ndjson")
        try Data((lines.map { JSONLine.encode($0) }.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url.path
    }

    /// Where a transfer-log line's file went, for a job with one destination.
    private func loggedTarget(_ line: JSONObject) -> String? {
        ((line["destinations"] as? JSONObject)?.values.first as? JSONObject)?["target"] as? String
    }

    func testPlannedOffloadReportsPlanAndTargetsInTransferLog() async throws {
        let collector = LineCollector()
        let server = try CopydServer.open(home: fixture.home, out: collector.writer, ffprobe: nil)
        try await server.startup(watchVolumes: false)
        let nas = fixture.destination("nas")
        let clip = (1...3).map { "A001_C001.RDC/A001_C001_00\($0).R3D" }
        let planPath = try writePlan([
            ["schema": "wah-plan/1"],  // non-entry lines are ignored
        ] + clip.map { ["path": $0, "action": "copy", "targets": [nas: "Footage/D01/A/A001/" + $0]] as JSONObject } + [
            ["path": "A001_C001.RDC/A001_C001.RMD", "action": "skip"],
        ])
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [nas], "label": "A001",
            "planPath": planPath,
        ])
        XCTAssertTrue(started.ok, "\(started)")
        let plan = try XCTUnwrap(started.result["plan"] as? JSONObject)
        XCTAssertEqual(plan["entries"] as? Int, 4)
        XCTAssertEqual(plan["registeredFiles"] as? Int, 4)
        XCTAssertEqual(plan["taskFiles"] as? Int, 3)
        XCTAssertEqual(plan["notCopied"] as? Int, 1)
        XCTAssertEqual(plan["unplannedFiles"] as? Int, 0)

        let completed = try await collector.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(completed["state"] as? String, "completed")
        let copied = fixture.root.appendingPathComponent("nas/A001/Footage/D01/A/A001/A001_C001.RDC/A001_C001_002.R3D")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))

        let lines = try String(contentsOfFile: try XCTUnwrap(completed["transferLogPath"] as? String), encoding: .utf8)
            .split(separator: "\n").map { try JSONLine.decode(String($0)) }
        let targets = lines.compactMap(loggedTarget)
        XCTAssertEqual(targets.count, 3)
        XCTAssertTrue(targets.allSatisfy { $0.hasPrefix("Footage/D01/A/A001/A001_C001.RDC/") })

        // Re-run keeps the original job's targets and skips.
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        let rerun = try await server.request(collector, id: "2", cmd: "rerun", params: ["jobId": jobId, "start": false])
        XCTAssertEqual(rerun.result["filesTotal"] as? Int, 3)
        let rerunId = try XCTUnwrap(rerun.result["jobId"] as? String)
        let bases = try await server.bundle.dbPool.read { db in
            try String?.fetchAll(db, sql: "SELECT targetBase FROM copyTask WHERE jobId = ?", arguments: [rerunId])
        }
        XCTAssertEqual(Set(bases), [Optional("Footage/D01/A/A001")])
    }

    /// An old project sorted into folders: source folders are dropped, a RED
    /// clip and a Mac package stay whole.
    func testSortedOffloadDropsSourceFolders() async throws {
        let targets = [
            "Footage/CamA/A001.braw": "ORIGINALS/02/A/A001.braw",
            "Footage/CamB/B001.RDC/B001_001.R3D": "ORIGINALS/02/B/B001.RDC/B001_001.R3D",
            "Footage/CamB/B001.RDC/B001_002.R3D": "ORIGINALS/02/B/B001.RDC/B001_002.R3D",
            "Graphics/Logos/v2/logo.png": "GFX/logo.png",
            "Edit/Show.fcpbundle/Event/data.plist": "PROJECTS/Show.fcpbundle/Event/data.plist",
            "Notes/todo.txt": "todo.txt",
        ]
        let source = fixture.root.appendingPathComponent("old-project")
        for path in targets.keys {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
        }
        let collector = LineCollector()
        let server = try CopydServer.open(home: fixture.home, out: collector.writer, ffprobe: nil)
        try await server.startup(watchVolumes: false)
        let nas = fixture.destination("nas")
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": source.path, "destinations": [nas], "label": "OLD", "reports": ["csv"],
            "planPath": try writePlan(targets.map { ["path": $0.key, "action": "copy", "targets": [nas: $0.value]] }),
        ])
        XCTAssertTrue(started.ok, "\(started)")
        let completed = try await collector.waitFor { $0["event"] as? String == "jobCompleted" }
        XCTAssertEqual(completed["state"] as? String, "completed")

        for (path, target) in targets {
            let copy = try? Data(contentsOf: URL(fileURLWithPath: nas).appendingPathComponent(target))
            XCTAssertEqual(copy, Data(path.utf8), target)
        }
        let log = try String(contentsOfFile: try XCTUnwrap(completed["transferLogPath"] as? String), encoding: .utf8)
            .split(separator: "\n").map { try JSONLine.decode(String($0)) }
        let logged = log.reduce(into: [String: String]()) { found, line in
            if let path = line["path"] as? String { found[path] = loggedTarget(line) }
        }
        XCTAssertEqual(logged, targets)

        // Each folder's ASC-MHL history lists the files where they are now.
        let history = URL(fileURLWithPath: nas).appendingPathComponent("ORIGINALS/02/B/ascmhl")
        XCTAssertEqual(try MHLReader.readLatestGeneration(ascmhlFolder: history).entries.map(\.relativePath),
                       ["B001.RDC/B001_001.R3D", "B001.RDC/B001_002.R3D"])
        let verify = try await server.request(collector, id: "2", cmd: "mhlVerify", params: ["manifestPath": nas + "/GFX"])
        let verifyId = try XCTUnwrap(verify.result["jobId"] as? String)
        let verified = try await collector.waitFor {
            $0["event"] as? String == "jobCompleted" && $0["jobId"] as? String == verifyId
        }
        XCTAssertEqual(verified["state"] as? String, "completed")

        let ready = try await collector.waitFor { $0["event"] as? String == "reportsReady" }
        let csv = try XCTUnwrap((ready["reports"] as? [JSONObject])?.first { $0["scope"] as? String == "job" }?["path"] as? String)
        let report = try String(contentsOfFile: csv, encoding: .utf8)
        for (path, target) in targets { XCTAssertTrue(report.contains("\(target),\(path),"), target) }

        // A re-run plans the same places.
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        let rerun = try await server.request(collector, id: "3", cmd: "rerun", params: ["jobId": jobId, "start": false])
        let rerunId = try XCTUnwrap(rerun.result["jobId"] as? String)
        let planned = try await server.bundle.dbPool.read { db in
            try String.fetchAll(db, sql: """
                SELECT \(CopyTaskDestinationRecord.targetPathSQL) FROM copyTask t
                JOIN copyTaskDestination d ON d.taskId = t.id WHERE t.jobId = ?
                """, arguments: [rerunId])
        }
        XCTAssertEqual(Set(planned), Set(targets.values))
    }

    /// Even with `overwrite`, one file of a job may never replace another.
    func testTwoFilesWithTheSameTargetAreRefused() async throws {
        let collector = LineCollector()
        let server = try CopydServer.open(home: fixture.home, out: collector.writer, ffprobe: nil)
        try await server.startup(watchVolumes: false)
        let nas = fixture.destination("nas")
        let response = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [nas], "label": "A001", "overwrite": true,
            "planPath": try writePlan([
                ["path": "v1/Logo.png", "action": "copy", "targets": [nas: "GFX/Logo.png"]],
                ["path": "v2/logo.png", "action": "copy", "targets": [nas: "GFX/logo.png"]],
            ]),
        ])
        let error = try XCTUnwrap(response["error"] as? JSONObject)
        XCTAssertEqual(error["code"] as? String, "bad_request")
        XCTAssertTrue((error["message"] as? String ?? "").contains("two files would be copied to '\(nas)/GFX/logo.png'"), "\(error)")
    }

    func testMalformedPlanIsRejected() async throws {
        let collector = LineCollector()
        let server = try CopydServer.open(home: fixture.home, out: collector.writer, ffprobe: nil)
        try await server.startup(watchVolumes: false)
        let nas = fixture.destination("nas")
        for (line, expected) in [
            (["path": "x.R3D", "action": "teleport"] as JSONObject, "unknown action"),
            (["path": "x.R3D", "action": "copy"], "needs targets"),
            (["path": "x.R3D", "action": "copy", "targets": ["/elsewhere": "x.R3D"]], "not one of the destinations"),
            (["path": "x.R3D", "action": "copy", "targets": [nas: "Footage/other.R3D"]], "must keep the file's name"),
            (["path": "x.R3D", "action": "copy", "targets": [nas: "../x.R3D"]], "invalid target"),
        ] {
            let response = try await server.request(collector, id: UUID().uuidString, cmd: "startJob", params: [
                "source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001",
                "planPath": try writePlan([line]),
            ])
            let error = try XCTUnwrap(response["error"] as? JSONObject)
            XCTAssertEqual(error["code"] as? String, "bad_request")
            XCTAssertTrue((error["message"] as? String ?? "").contains(expected), "\(error)")
        }
    }
}
