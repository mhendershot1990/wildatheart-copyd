import Foundation
import LibraryKit

/// `report` command, the `reports` option of `startJob`, and the automatic
/// reports written when such a job settles.
///
/// Event (stdout only — the wildatheart server has no use for it):
/// `{"event": "reportsReady", "jobId", "trigger": "command|jobCompleted",
///   "reports": [{"format", "path", "sha256", "bytes", "scope": "job|folder",
///   "targetBase"?, "destinationId"?}], "metadataRecords", "errors"?, externalRef/metadata}`
extension CopydServer {
    /// `{jobId, formats?: ["pdf","csv","ale"], outputDir?, targetBase?, nextToMHL?}`
    func report(_ params: Params) async throws -> JSONObject {
        let job = try await requireJob(try params.string("jobId"))
        guard job.state != .running, job.state != .scheduled else {
            throw CopydError.invalidState("job \(job.id) is \(job.state.rawValue); reports need a finished job")
        }
        let formats = try Self.reportFormats(params, key: "formats", fallback: ReportFormat.allCases)
        guard !formats.isEmpty else { throw CopydError.badRequest("formats is empty") }
        let outputDir = params.optionalString("outputDir").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.reportsURL(jobId: job.id)
        let scope: ReportScope = params.optionalString("targetBase").map { .folder($0) } ?? .job
        return try await produceReports(
            job: job, formats: formats, outputDir: outputDir, scope: scope,
            nextToMHL: params.bool("nextToMHL", default: false), trigger: "command"
        )
    }

    /// After `jobCompleted` (and the metadata probe): the formats `startJob`
    /// asked for, into `<home>/reports/<jobId>/` and next to each
    /// destination's ASC-MHL.
    func writeAutomaticReports(jobId: String) async {
        let formats = reportStore.formats(jobId: jobId)
        guard !formats.isEmpty, let job = try? await requireJob(jobId), job.mode == .offload || job.mode == .index else {
            return
        }
        do {
            _ = try await produceReports(
                job: job, formats: formats, outputDir: home.reportsURL(jobId: jobId), scope: .job,
                nextToMHL: job.mode == .offload, trigger: "jobCompleted"
            )
        } catch {
            out.send(["event": "internalError", "message": "reports failed for \(jobId): \(error)"])
        }
    }

    func produceReports(
        job: CopyJobRecord, formats: [ReportFormat], outputDir: URL, scope: ReportScope, nextToMHL: Bool, trigger: String
    ) async throws -> JSONObject {
        let dbPool = bundle.dbPool
        let store = reportStore
        let metadataURL = home.metadataURL(jobId: job.id)
        let staging = home.reports.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let ref = refFields(jobId: job.id)
        let jobId = job.id
        let placeNextToMHL = nextToMHL && job.mode == .offload

        // Rendering a big job takes a while: keep the actor free.
        let (records, produced, placed, errors) = try await Task.detached(priority: .utility) {
            let records = try store.syncMetadata(jobId: jobId, from: metadataURL)
            let produced = try JobReports.render(
                dbPool: dbPool, jobId: jobId, scope: scope, formats: formats, directory: outputDir, ref: ref
            )
            guard placeNextToMHL else { return (records, produced, [ProducedReport](), [JSONObject]()) }
            let (placed, errors) = try JobReports.placeNextToMHL(
                dbPool: dbPool, jobId: jobId, formats: formats, jobReports: scope == .job ? produced : [],
                staging: staging, ref: ref
            )
            return (records, produced, placed, errors)
        }.value

        var payload = ref
        payload["jobId"] = jobId
        payload["trigger"] = trigger
        payload["reports"] = (produced + placed).map(\.json)
        payload["metadataRecords"] = records
        if !errors.isEmpty { payload["errors"] = errors }
        var line = payload
        line["event"] = "reportsReady"
        out.send(line)
        return payload
    }

    /// A `[String]` of report formats; anything else present is an error.
    static func reportFormats(_ params: Params, key: String, fallback: [ReportFormat]) throws -> [ReportFormat] {
        if let value = params.raw[key], !(value is NSNull), !(value is [String]) {
            throw CopydError.badRequest("'\(key)' must be an array of report formats (pdf, csv, ale)")
        }
        return try ReportFormat.parse(params.optionalStrings(key), fallback: fallback)
    }
}
