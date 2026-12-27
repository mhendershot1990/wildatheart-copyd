import CopyEngineKit
@testable import CopydCore
import CryptoKit
import Foundation
import GRDB
import LibraryKit
import PDFKit
import XCTest

final class ReportTests: XCTestCase {
    private var fixture: CopydFixture!

    override func setUpWithError() throws {
        fixture = try CopydFixture()
    }

    override func tearDown() {
        fixture.cleanup()
    }

    private func openServer(_ collector: LineCollector) async throws -> CopydServer {
        let server = try CopydServer.open(home: fixture.home, out: collector.writer, ffprobe: nil)
        try await server.startup(watchVolumes: false)
        return server
    }

    private func sha256(_ path: String) throws -> String {
        SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path))).map { String(format: "%02x", $0) }.joined()
    }

    private func csvRows(_ path: String) throws -> [[String]] {
        try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\r\n").map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
    }

    private func reports(_ object: JSONObject) -> [JSONObject] {
        object["reports"] as? [JSONObject] ?? []
    }

    // MARK: - Automatic reports

    func testStartJobReportsAreWrittenAtHomeAndNextToEachMHL() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let nas = fixture.destination("nas"), shuttle = fixture.destination("shuttle")
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [nas, shuttle], "label": "A001",
            "externalRef": "offload-1", "hashAlgos": ["md5"], "reports": ["pdf", "csv", "ale"],
        ])
        XCTAssertTrue(started.ok, "\(started)")
        XCTAssertEqual(started.result["reports"] as? [String], ["pdf", "csv", "ale"])
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)

        let ready = try await collector.waitFor { $0["event"] as? String == "reportsReady" }
        XCTAssertEqual(ready["trigger"] as? String, "jobCompleted")
        XCTAssertEqual(ready["externalRef"] as? String, "offload-1")
        XCTAssertNil(ready["errors"])
        // After the metadata probe, so the reports carry clip metadata.
        let names = collector.all.compactMap { $0["event"] as? String }
        XCTAssertLessThan(try XCTUnwrap(names.firstIndex(of: "metadataReady")), try XCTUnwrap(names.firstIndex(of: "reportsReady")))
        XCTAssertGreaterThan(ready["metadataRecords"] as? Int ?? 0, 0)

        let all = reports(ready)
        XCTAssertEqual(all.count, 3 + 3 * 2, "home copy + one copy per destination")
        for report in all {
            let path = try XCTUnwrap(report["path"] as? String)
            XCTAssertEqual(report["sha256"] as? String, try sha256(path), path)
            XCTAssertFalse((path as NSString).lastPathComponent.hasPrefix("."), "no temp files reported")
        }
        let home = all.filter { $0["destinationId"] == nil }
        XCTAssertEqual(Set(home.compactMap { $0["format"] as? String }), ["pdf", "csv", "ale"])
        XCTAssertTrue(home.allSatisfy { ($0["path"] as? String)?.hasPrefix(fixture.home.reportsURL(jobId: jobId).path) == true })
        for dest in [nas, shuttle] {
            let copies = all.filter { ($0["path"] as? String)?.hasPrefix(dest + "/ascmhl/") == true }
            XCTAssertEqual(copies.count, 3, dest)
        }
        // No temp files left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: nas + "/ascmhl").filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])

        // CSV: every file, checksums, per-destination state, clip metadata.
        let csvPath = try XCTUnwrap(home.first { $0["format"] as? String == "csv" }?["path"] as? String)
        let rows = try csvRows(csvPath)
        let header = rows[0]
        XCTAssertEqual(rows.count, 1 + 4)
        for column in ["targetPath", "xxh64", "md5", "metadataStatus", "state@\(nas)", "xxh64@\(shuttle)"] {
            XCTAssertTrue(header.contains(column), column)
        }
        func cell(_ row: [String], _ name: String) -> String { row[header.firstIndex(of: name)!] }
        let r3dRows = rows.dropFirst().filter { cell($0, "targetPath").hasSuffix(".R3D") }
        XCTAssertEqual(r3dRows.count, 3)
        for row in r3dRows {
            XCTAssertEqual(cell(row, "state"), "done")
            XCTAssertEqual(cell(row, "state@\(nas)"), "verified")
            XCTAssertEqual(cell(row, "xxh64@\(shuttle)"), cell(row, "xxh64"))
            XCTAssertEqual(cell(row, "verifiedCopies"), "2")
            XCTAssertEqual(cell(row, "clip"), "A001_C001")
            XCTAssertEqual(cell(row, "md5").count, 32)
        }
        // One probe record for the clip (the fixture's bytes sniff as
        // `unknown`), applied to every segment.
        XCTAssertEqual(Set(r3dRows.map { cell($0, "format") + "/" + cell($0, "metadataStatus") }), ["unknown/unsupported"])

        // ALE: one row for the RED clip, not one per segment.
        let alePath = try XCTUnwrap(home.first { $0["format"] as? String == "ale" }?["path"] as? String)
        let ale = try String(contentsOfFile: alePath, encoding: .utf8)
        XCTAssertTrue(ale.hasPrefix("Heading\nFIELD_DELIM\tTABS\n"))
        let data = ale.components(separatedBy: "Data\n")[1].split(separator: "\n")
        XCTAssertEqual(data.count, 1)
        XCTAssertTrue(data[0].hasPrefix("A001_C001\t"))
        XCTAssertTrue(data[0].contains("A001_C001.RDC/A001_C001_001.R3D"))
        XCTAssertTrue(data[0].hasSuffix("\t3\tOK"))

        // PDF: readable, with the summary and the file list.
        let pdfPath = try XCTUnwrap(home.first { $0["format"] as? String == "pdf" }?["path"] as? String)
        let document = try XCTUnwrap(PDFDocument(url: URL(fileURLWithPath: pdfPath)))
        let text = document.string ?? ""
        for expected in ["Offload Report", "offload-1", "Destinations (2)", "Clips & media (1)", "Files (4)", "A001_C001_002.R3D", "md5"] {
            XCTAssertTrue(text.contains(expected), "PDF lacks \(expected)")
        }

        // Reports inside ascmhl/ don't disturb the ASC-MHL history.
        let verify = try await server.request(collector, id: "2", cmd: "mhlVerify", params: ["manifestPath": nas])
        let verifyId = try XCTUnwrap(verify.result["jobId"] as? String)
        let verified = try await collector.waitFor {
            $0["event"] as? String == "jobCompleted" && $0["jobId"] as? String == verifyId
        }
        XCTAssertEqual(verified["state"] as? String, "completed")
        XCTAssertEqual(verified["filesTotal"] as? Int, 4)
    }

    func testPlannedJobGetsOneReportPerTargetFolder() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let planURL = fixture.root.appendingPathComponent("plan.ndjson")
        let nas = fixture.destination("nas")
        let plan: [JSONObject] = [
            ["path": "A001_C001.RDC/A001_C001_001.R3D", "action": "copy", "targets": [nas: "Footage/A001/A001_C001.RDC/A001_C001_001.R3D"]],
            ["path": "A001_C001.RDC/A001_C001_002.R3D", "action": "copy", "targets": [nas: "Footage/A001/A001_C001.RDC/A001_C001_002.R3D"]],
            ["path": "A001_C001.RDC/A001_C001_003.R3D", "action": "copy", "targets": [nas: "Footage/A001/A001_C001.RDC/A001_C001_003.R3D"]],
            ["path": "A001_C001.RDC/A001_C001.RMD", "action": "copy", "targets": [nas: "Sidecars/A001/A001_C001.RDC/A001_C001.RMD"]],
        ]
        try Data((plan.map { JSONLine.encode($0) }.joined(separator: "\n") + "\n").utf8).write(to: planURL)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [nas], "label": "A001", "planPath": planURL.path,
            "reports": ["csv"],
        ])
        XCTAssertTrue(started.ok, "\(started)")

        let ready = try await collector.waitFor { $0["event"] as? String == "reportsReady" }
        let all = reports(ready)
        XCTAssertEqual(all.count, 1 + 2)

        let jobCSV = try XCTUnwrap(all.first { $0["scope"] as? String == "job" }?["path"] as? String)
        XCTAssertEqual(try csvRows(jobCSV).count, 1 + 4)

        let footage = try XCTUnwrap(all.first { $0["targetBase"] as? String == "Footage/A001" })
        let footagePath = try XCTUnwrap(footage["path"] as? String)
        XCTAssertTrue(footagePath.hasPrefix(nas + "/Footage/A001/ascmhl/"))
        let footageRows = try csvRows(footagePath)
        XCTAssertEqual(footageRows.count, 1 + 3)
        XCTAssertTrue(footageRows.dropFirst().allSatisfy { $0[0].hasPrefix("Footage/A001/A001_C001.RDC/") }, "\(footageRows)")

        let sidecars = try XCTUnwrap(all.first { $0["targetBase"] as? String == "Sidecars/A001" }?["path"] as? String)
        XCTAssertTrue(sidecars.hasPrefix(nas + "/Sidecars/A001/ascmhl/"))
        XCTAssertEqual(try csvRows(sidecars).count, 1 + 1)
    }

    // MARK: - report command

    func testReportCommand() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let nas = fixture.destination("nas")
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [nas], "label": "A/001: day 1",
        ])
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        try await collector.waitFor { $0["event"] as? String == "metadataReady" }
        XCTAssertTrue(collector.events("reportsReady").isEmpty, "no reports unless asked for")

        let outputDir = fixture.root.appendingPathComponent("out/reports").path
        let response = try await server.request(collector, id: "2", cmd: "report", params: [
            "jobId": jobId, "formats": ["csv", "pdf"], "outputDir": outputDir,
        ])
        XCTAssertTrue(response.ok, "\(response)")
        let produced = reports(response.result)
        XCTAssertEqual(produced.map { $0["format"] as? String }, ["csv", "pdf"])
        for report in produced {
            let path = try XCTUnwrap(report["path"] as? String)
            XCTAssertTrue(path.hasPrefix(outputDir + "/"))
            XCTAssertEqual((path as NSString).lastPathComponent.hasPrefix("A_001_ day 1_\(jobId.prefix(8))_report."), true, path)
            XCTAssertEqual(report["sha256"] as? String, try sha256(path))
            XCTAssertEqual(report["bytes"] as? Int, try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int)
        }
        let event = try XCTUnwrap(collector.events("reportsReady").first)
        XCTAssertEqual(event["trigger"] as? String, "command")
        XCTAssertEqual(reports(event).count, 2)

        // Default formats and folder; nextToMHL adds the per-destination copies.
        let again = try await server.request(collector, id: "3", cmd: "report", params: ["jobId": jobId, "nextToMHL": true])
        let all = reports(again.result)
        XCTAssertEqual(all.count, 6)
        XCTAssertEqual(all.filter { ($0["path"] as? String)?.hasPrefix(fixture.home.reportsURL(jobId: jobId).path) == true }.count, 3)
        XCTAssertEqual(all.filter { ($0["path"] as? String)?.hasPrefix(nas + "/ascmhl/") == true }.count, 3)

        // Errors.
        let unknownFormat = try await server.request(collector, id: "4", cmd: "report", params: ["jobId": jobId, "formats": ["docx"]])
        XCTAssertEqual((unknownFormat["error"] as? JSONObject)?["code"] as? String, "bad_request")
        let missing = try await server.request(collector, id: "5", cmd: "report", params: ["jobId": "nope"])
        XCTAssertEqual((missing["error"] as? JSONObject)?["code"] as? String, "not_found")
        let badOption = try await server.request(collector, id: "6", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [nas], "label": "x", "reports": "pdf",
        ])
        XCTAssertEqual((badOption["error"] as? JSONObject)?["code"] as? String, "bad_request")
    }

    func testRerunKeepsReportOption() async throws {
        let collector = LineCollector()
        let server = try await openServer(collector)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": fixture.card.path, "destinations": [fixture.destination("nas")], "label": "A001",
            "reports": ["ale"], "start": false,
        ])
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        let rerun = try await server.request(collector, id: "2", cmd: "rerun", params: ["jobId": jobId, "start": false])
        XCTAssertEqual(rerun.result["reports"] as? [String], ["ale"])
        let overridden = try await server.request(collector, id: "3", cmd: "rerun", params: [
            "jobId": jobId, "start": false, "reports": [],
        ])
        XCTAssertNil(overridden.result["reports"])
        let running = try await server.request(collector, id: "4", cmd: "report", params: ["jobId": jobId])
        XCTAssertEqual((running["error"] as? JSONObject)?["code"] as? String, "invalid_state")
    }

    // MARK: - Large jobs: paging and bounded PDF

    func testLargeJobStreamsEveryRowAndSummarisesThePDF() async throws {
        // An index job over a card of 1,500 small files in 30 folders.
        let card = fixture.root.appendingPathComponent("bigcard", isDirectory: true)
        for folder in 0..<30 {
            let dir = card.appendingPathComponent(String(format: "DIR%02d", folder), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for index in 0..<50 {
                try Data("\(folder)-\(index)".utf8).write(to: dir.appendingPathComponent(String(format: "F%03d.MOV", index)))
            }
        }
        let collector = LineCollector()
        let server = try await openServer(collector)
        let started = try await server.request(collector, id: "1", cmd: "startJob", params: [
            "source": card.path, "label": "BIG", "mode": "index",
        ])
        let jobId = try XCTUnwrap(started.result["jobId"] as? String)
        try await collector.waitFor(timeout: 120) { $0["event"] as? String == "jobCompleted" }

        // Keyset paging with a tiny page: every task exactly once, in path order.
        var source = JobReportSource(dbPool: server.bundle.dbPool, jobId: jobId, scope: .job)
        source.pageSize = 7
        var paths: [String] = []
        var largestPage = 0
        try source.forEachFile { rows in
            largestPage = max(largestPage, rows.count)
            paths += rows.map(\.relativePath)
            return true
        }
        XCTAssertEqual(paths.count, 1_500)
        XCTAssertEqual(Set(paths).count, 1_500)
        XCTAssertEqual(paths, paths.sorted())
        XCTAssertEqual(largestPage, 7)

        let (folders, total) = try source.folders(limit: 10)
        XCTAssertEqual(total, 30)
        XCTAssertEqual(folders.count, 10)
        XCTAssertEqual(folders.first?.files, 50)
        XCTAssertEqual(try source.mediaItemCount(), 1_500)

        // Over the file-list limit, the PDF summarises (per media item and
        // folder, both capped) instead of listing every file.
        let summary = try source.summary()
        let pdf = fixture.root.appendingPathComponent("big.pdf")
        var limits = JobReportPDF.Limits()
        limits.fileListLimit = 1_000
        limits.mediaLimit = 100
        limits.folderLimit = 10
        try JobReportPDF.write(source: source, summary: summary, limits: limits, to: pdf)
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        XCTAssertLessThan(document.pageCount, 10)
        let text = document.string ?? ""
        XCTAssertTrue(text.contains("1500 files — too many to list here"))
        XCTAssertTrue(text.contains("1400 more clips/media files"))
        XCTAssertTrue(text.contains("20 more folders"))

        // The CSV always lists every file.
        let csv = fixture.root.appendingPathComponent("big.csv")
        try JobReportCSV.write(source: source, summary: summary, to: csv)
        XCTAssertEqual(try csvRows(csv.path).count, 1 + 1_500)
    }

    // MARK: - Units

    func testALEHeadingUsesTheItemsFrameRateAndHeight() {
        var heading = ALEHeading()
        heading.add(fps: "25", height: 2160)
        heading.add(fps: "23.976", height: 1080)
        heading.add(fps: "23.976", height: 1080)
        heading.add(fps: nil, height: nil)  // audio: no vote
        XCTAssertEqual(heading.fps, "23.976")
        XCTAssertEqual(heading.videoFormat, "1080")

        var tie = ALEHeading()
        tie.add(fps: "25", height: 576)
        tie.add(fps: "29.97", height: 486)
        XCTAssertEqual(tie.fps, "25", "a tie goes to the first item in report order")
        XCTAssertEqual(tie.videoFormat, "PAL")

        var uhd = ALEHeading()
        uhd.add(fps: "24", height: 2160)
        XCTAssertEqual(uhd.videoFormat, "CUSTOM")
        uhd.add(fps: nil, height: 720)
        uhd.add(fps: nil, height: 720)
        XCTAssertEqual(uhd.videoFormat, "720")

        let unknown = ALEHeading()
        XCTAssertEqual(unknown.fps, ALEHeading.defaultFPS)
        XCTAssertEqual(unknown.videoFormat, ALEHeading.defaultVideoFormat)
    }

    func testFileNamesAndTimecodes() {
        XCTAssertEqual(JobReports.fileName(label: "A001", jobId: "12345678-abcd", format: .pdf), "A001_12345678_report.pdf")
        XCTAssertEqual(JobReports.fileName(label: "../x/y", jobId: "abcdefgh", format: .csv), "_._x_y_abcdefgh_report.csv")
        XCTAssertEqual(JobReports.fileName(label: "", jobId: "abcdefgh", format: .ale), "job_abcdefgh_report.ale")
        XCTAssertEqual(ReportFormatting.timecode(frames: 24 * 3661 + 5, fps: 24000.0 / 1001), "01:01:01:05")
        XCTAssertEqual(ReportFormatting.frames(timecode: "01:00:00:10", fps: 25), 90_010)
        XCTAssertNil(ReportFormatting.frames(timecode: "01:00:00;10", fps: 29.97))
        XCTAssertEqual(ReportFormatting.fps(24000.0 / 1001), "23.976")
        XCTAssertEqual(ReportFormatting.fps(25), "25")
        XCTAssertEqual(JobReportCSV.quote("a,\"b\""), "\"a,\"\"b\"\"\"")
    }
}
