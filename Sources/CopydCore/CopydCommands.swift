import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

// MARK: - Command handlers

extension CopydServer {
    func hello() -> JSONObject {
        [
            "protocol": CopydVersion.protocolVersion,
            "version": CopydVersion.current,
            "home": home.root.path,
            "spool": home.spool.path,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "hashAlgorithms": HashAlgorithm.allCases.map(\.rawValue),
            "ffprobe": ffprobe?.executable.path ?? NSNull(),
            "reportFormats": ReportFormat.allCases.map(\.rawValue),
        ]
    }

    func status() async throws -> JSONObject {
        let active = try await bundle.dbPool.read { db in
            try CopyJobRecord
                .filter([JobState.running.rawValue, JobState.scheduled.rawValue, JobState.suspended.rawValue]
                    .contains(Column("state")))
                .filter(Column("isStaging") == false)
                .order(Column("createdAt"))
                .fetchAll(db)
        }
        return [
            "queue": await engine.scheduledQueueOrder(),
            "activeJobs": active.map { jobJSON($0) },
            "spoolPending": spool.pending().count,
        ]
    }

    func scan(_ params: Params) async throws -> JSONObject {
        let root = URL(fileURLWithPath: try params.string("source"))
        let filter = try Self.parseFilter(params.object("filter"))
        let manifests = home.manifests
        let frameExtensions = Self.frameExtensions(params) ?? ClipDetector.defaultFrameExtensions
        // File-system walk: run off the actor so other commands stay responsive.
        let result = try await Task.detached(priority: .userInitiated) {
            try CardScan.run(root: root, filter: filter, manifestsDir: manifests, frameExtensions: frameExtensions)
        }.value
        return result.json
    }

    func group(_ params: Params) async throws -> JSONObject {
        let manifest = URL(fileURLWithPath: try params.string("manifestPath"))
        return try await Task.detached(priority: .userInitiated) { try ClipList.write(manifest: manifest) }.value
    }

    func startJob(_ params: Params) async throws -> JSONObject {
        let mode: JobMode = try params.enumValue("mode", default: .offload)
        guard mode == .offload || mode == .index else {
            throw CopydError.badRequest("startJob mode must be 'offload' or 'index' (use verify/mhlVerify)")
        }
        let source = URL(fileURLWithPath: try params.string("source"))
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CopydError.notFound("source folder \(source.path)")
        }
        let destinations = (params.optionalStrings("destinations") ?? []).map { URL(fileURLWithPath: $0) }
        if mode == .offload, destinations.isEmpty {
            throw CopydError.badRequest("offload needs at least one destination")
        }
        guard Set(destinations.map(\.path)).count == destinations.count else {
            throw CopydError.badRequest("a destination is listed twice")
        }
        for destination in destinations {
            do {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            } catch {
                throw CopydError.failed("cannot create destination \(destination.path): \(error.localizedDescription)")
            }
        }

        let engine = engine
        let label = try params.string("label")
        let hashAlgos = try Self.parseHashAlgos(params.optionalStrings("hashAlgos"))
        let verifyMode: VerifyMode = try params.enumValue("verifyMode", default: .standard)
        let maxRetries = max(1, params.int("maxRetries", default: 2))
        let preserveAttributes: AttributePreservation = try params.enumValue("preserveAttributes", default: .datesPerms)
        let filter = try Self.parseFilter(params.object("filter"))
        let eject = params.bool("ejectSourceWhenDone", default: false)
        // Files already at a target path are refused (`target_exists`) unless
        // the client explicitly opts in; replacing is verify-then-swap safe.
        let overwrite = params.bool("overwrite", default: false)
        let frameExtensions = Self.frameExtensions(params)
        let reportFormats = try Self.reportFormats(params, key: "reports", fallback: [])

        // Copy plan (optional): loaded into the plan table, looked up per
        // directory during creation, then discarded.
        let plans = self.plans
        let loadedPlan = try params.optionalString("planPath").map { path in
            try plans.load(from: URL(fileURLWithPath: path), destinations: destinations)
        }
        let planSource = loadedPlan.map { plans.source(planId: $0.planId) }
        defer { if let loadedPlan { plans.discard(planId: loadedPlan.planId) } }

        // Scanning + inserting a big card takes a while: run it off this
        // actor so status/pause/cancel stay responsive meanwhile.
        let jobId = try await Task.detached(priority: .userInitiated) {
            try engine.createJob(
            source: source,
            destinations: destinations,
            label: label,
            targetFolderId: LibraryBundle.rootFolderID,
            mode: mode,
            hashAlgos: hashAlgos,
            verifyMode: verifyMode,
            maxRetries: maxRetries,
            preserveAttributes: preserveAttributes,
            filter: filter,
            ejectSourceWhenDone: eject,
            plan: planSource,
            overwrite: overwrite,
            frameExtensions: frameExtensions
            )
        }.value
        try saveRef(jobId: jobId, params: params)
        try reportStore.saveFormats(jobId: jobId, formats: reportFormats)
        var accepted = try await acceptedJSON(jobId: jobId)
        if let loadedPlan, let planSource {
            accepted["plan"] = try await planSummary(jobId: jobId, entries: loadedPlan.entries, unplanned: planSource.unplannedCount)
        }
        announceAccepted(accepted, jobId: jobId)
        if params.bool("start", default: true) {
            try await engine.start(jobId: jobId)
        }
        return accepted
    }

    func control(_ params: Params, _ action: (CopyEngine, String) async throws -> Void) async throws -> JSONObject {
        let jobId = try params.string("jobId")
        try await requireJob(jobId)
        try await action(engine, jobId)
        return try await jobDetail(jobId: jobId)
    }

    func moveJob(_ params: Params) async throws -> JSONObject {
        let jobId = try params.string("jobId")
        let direction: MoveDirection
        switch try params.string("direction") {
        case "up": direction = .up
        case "down": direction = .down
        default: throw CopydError.badRequest("direction must be 'up' or 'down'")
        }
        await engine.moveScheduledJob(jobId: jobId, direction: direction)
        return ["queue": await engine.scheduledQueueOrder()]
    }

    /// Creates a new job with exactly the original's settings (source,
    /// destinations, algorithms, verify mode, retries, attributes, filter).
    func rerun(_ params: Params) async throws -> JSONObject {
        let original = try await requireJob(try params.string("jobId"))
        guard original.mode == .offload || original.mode == .index else {
            throw CopydError.badRequest("only offload/index jobs can be re-run")
        }
        let destinations = try await bundle.dbPool.read { db in
            try CopyDestinationRecord.filter(Column("jobId") == original.id).fetchAll(db)
        }
        let filter = original.filterJSON
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode(FileFilter.self, from: $0) }
        let dbPool = bundle.dbPool
        let planned = try await dbPool.read { db in
            try OriginalJobPlan.wasPlanned(jobId: original.id, assetId: original.assetId, db: db)
        }
        let plan: CopyPlanSource? = planned ? OriginalJobPlan(dbPool: dbPool, jobId: original.id, mode: original.mode) : nil
        let reportFormats = try Self.reportFormats(params, key: "reports", fallback: reportStore.formats(jobId: original.id))
        let engine = engine
        let label = params.optionalString("label") ?? original.label
        // A re-run into the same destinations finds the original's copies
        // there: they're refused unless `overwrite` (default: the original's).
        let overwrite = params.bool("overwrite", default: original.overwrite)
        let jobId = try await Task.detached(priority: .userInitiated) {
            try engine.createJob(
                source: URL(fileURLWithPath: original.sourcePath),
                destinations: destinations.map { URL(fileURLWithPath: $0.rootPath) },
                label: label,
                targetFolderId: LibraryBundle.rootFolderID,
                mode: original.mode,
                hashAlgos: Self.parseHashCSV(original.hashAlgos),
                verifyMode: original.verifyMode,
                maxRetries: original.maxRetries,
                preserveAttributes: original.preserveAttributes,
                filter: filter,
                ejectSourceWhenDone: original.ejectSourceWhenDone,
                plan: plan,
                overwrite: overwrite,
                frameExtensions: original.frameExtensions.map(Self.parseFrameCSV)
            )
        }.value
        try copyRef(from: original.id, to: jobId, params: params)
        try reportStore.saveFormats(jobId: jobId, formats: reportFormats)
        let accepted = try await acceptedJSON(jobId: jobId)
        announceAccepted(accepted, jobId: jobId)
        if params.bool("start", default: true) {
            try await engine.start(jobId: jobId)
        }
        return accepted
    }

    /// Re-hashes every verified copy made by an earlier offload job.
    func verify(_ params: Params) async throws -> JSONObject {
        let original = try await requireJob(try params.string("jobId"))
        guard let assetId = original.assetId else {
            throw CopydError.invalidState("job \(original.id) has no asset to verify")
        }
        let engine = engine
        let label = params.optionalString("label") ?? "Verify \(original.label)"
        let jobId = try await Task.detached(priority: .userInitiated) {
            try engine.createVerifyJob(assetId: assetId, label: label, hashAlgos: Self.parseHashCSV(original.hashAlgos))
        }.value
        try copyRef(from: original.id, to: jobId, params: params)
        try await engine.start(jobId: jobId)
        return try await acceptedJSON(jobId: jobId)
    }

    /// Verifies a folder against an ASC-MHL history (or MHL v1 file).
    func mhlVerify(_ params: Params) async throws -> JSONObject {
        let manifest = URL(fileURLWithPath: try params.string("manifestPath"))
        let engine = engine
        let label = params.optionalString("label") ?? "MHL verify \(manifest.lastPathComponent)"
        let jobId = try await Task.detached(priority: .userInitiated) {
            try engine.createMHLVerifyJob(manifestURL: manifest, label: label)
        }.value
        try saveRef(jobId: jobId, params: params)
        try await engine.start(jobId: jobId)
        return try await acceptedJSON(jobId: jobId)
    }

    func jobs(_ params: Params) async throws -> JSONObject {
        let limit = min(max(1, params.int("limit", default: 50)), 500)
        let records = try await bundle.dbPool.read { db in
            try CopyJobRecord.filter(Column("isStaging") == false)
                .order(Column("createdAt").desc).limit(limit).fetchAll(db)
        }
        return ["jobs": records.map { jobJSON($0) }]
    }

    func job(_ params: Params) async throws -> JSONObject {
        try await jobDetail(jobId: try params.string("jobId"))
    }

    /// Counts for a planned job: tasks created vs files registered.
    func planSummary(jobId: String, entries: Int, unplanned: Int) async throws -> JSONObject {
        try await bundle.dbPool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT j.filesTotal, j.bytesTotal, a.fileCount, a.totalBytes
                FROM copyJob j LEFT JOIN asset a ON a.id = j.assetId WHERE j.id = ?
                """, arguments: [jobId])
            let tasks: Int = row?[0] ?? 0
            let registered: Int = row?[2] ?? 0
            return [
                "entries": entries,
                "registeredFiles": registered,
                "registeredBytes": (row?[3] as Int64?) ?? 0,
                "taskFiles": tasks,
                "taskBytes": (row?[1] as Int64?) ?? 0,
                "notCopied": registered - tasks,
                "unplannedFiles": unplanned,
            ]
        }
    }

    /// (Re)probes a settled job's media and returns the metadata file summary.
    func probe(_ params: Params) async throws -> JSONObject {
        let jobId = try params.string("jobId")
        try await requireJob(jobId)
        return try await probeJob(jobId: jobId).json
    }

    /// (Re)writes the job's transfer log and returns its path.
    func transferLog(_ params: Params) async throws -> JSONObject {
        let jobId = try params.string("jobId")
        try await requireJob(jobId)
        let url = try writeTransferLog(jobId: jobId)
        return ["jobId": jobId, "transferLogPath": url.path]
    }
}

// MARK: - Shared helpers

extension CopydServer {
    @discardableResult
    func requireJob(_ jobId: String) async throws -> CopyJobRecord {
        guard let job = try await bundle.dbPool.read({ db in try CopyJobRecord.fetchOne(db, key: jobId) }) else {
            throw CopydError.notFound("job \(jobId)")
        }
        return job
    }

    nonisolated func jobJSON(_ job: CopyJobRecord) -> JSONObject {
        var object: JSONObject = [
            "jobId": job.id,
            "label": job.label,
            "state": job.state.rawValue,
            "mode": job.mode.rawValue,
            "sourcePath": job.sourcePath,
            "bytesTotal": job.bytesTotal,
            "bytesDone": job.bytesDone,
            "filesTotal": job.filesTotal,
            "filesDone": job.filesDone,
            "hashAlgos": job.hashAlgos.split(separator: ",").map(String.init),
            "verifyMode": job.verifyMode.rawValue,
            "maxRetries": job.maxRetries,
            "overwrite": job.overwrite,
            "frameExtensions": job.frameExtensions.map { Self.parseFrameCSV($0).sorted() } ?? NSNull(),
            "createdAt": JSONLine.timestamp(job.createdAt),
        ]
        if let startedAt = job.startedAt { object["startedAt"] = JSONLine.timestamp(startedAt) }
        if let finishedAt = job.finishedAt { object["finishedAt"] = JSONLine.timestamp(finishedAt) }
        if let summary = job.errorSummary { object["errorSummary"] = summary }
        for (key, value) in refFields(jobId: job.id) { object[key] = value }
        return object
    }

    nonisolated func refFields(jobId: String) -> JSONObject {
        refCache.fields(jobId: jobId) { refs.refFields(jobId: jobId) }
    }

    func jobDetail(jobId: String) async throws -> JSONObject {
        let (job, destinations) = try await bundle.dbPool.read { db -> (CopyJobRecord?, [CopyDestinationRecord]) in
            (try CopyJobRecord.fetchOne(db, key: jobId),
             try CopyDestinationRecord.filter(Column("jobId") == jobId).fetchAll(db))
        }
        guard let job else { throw CopydError.notFound("job \(jobId)") }
        var object = jobJSON(job)
        object["destinations"] = destinations.map { d -> JSONObject in
            ["id": d.id, "rootPath": d.rootPath, "status": d.status.rawValue]
        }
        let reports = reportStore.formats(jobId: jobId)
        if !reports.isEmpty { object["reports"] = reports.map(\.rawValue) }
        return object
    }

    func acceptedJSON(jobId: String) async throws -> JSONObject {
        try await jobDetail(jobId: jobId)
    }

    /// Announces a newly created job on stdout and in the server spool.
    func announceAccepted(_ accepted: JSONObject, jobId: String) {
        var event = accepted
        event["event"] = "jobAccepted"
        out.send(event)
        spoolEvent(type: "job.accepted", payload: accepted)
    }

    func saveRef(jobId: String, params: Params) throws {
        let externalRef = params.optionalString("externalRef")
        let metadata = params.object("metadata")
        guard externalRef != nil || metadata != nil else { return }
        let metadataJSON = metadata.map { JSONLine.encode($0) }
        try refs.save(JobRef(jobId: jobId, externalRef: externalRef, metadataJSON: metadataJSON))
        refCache.invalidate(jobId: jobId)
    }

    /// New jobs derived from an earlier one keep its client ref unless the
    /// request supplies a new one.
    func copyRef(from originalId: String, to jobId: String, params: Params) throws {
        if params.optionalString("externalRef") != nil || params.object("metadata") != nil {
            try saveRef(jobId: jobId, params: params)
        } else if let ref = refs.load(jobId: originalId) {
            try refs.save(JobRef(jobId: jobId, externalRef: ref.externalRef, metadataJSON: ref.metadataJSON))
            refCache.invalidate(jobId: jobId)
        }
    }

    nonisolated func writeTransferLog(jobId: String) throws -> URL {
        try TransferLogWriter.write(
            jobId: jobId, dbPool: bundle.dbPool, to: home.transferLogURL(jobId: jobId),
            extraHeader: refFields(jobId: jobId)
        )
    }

    static func parseHashAlgos(_ names: [String]?) throws -> [HashAlgorithm] {
        var algos: [HashAlgorithm] = [.xxh64]
        for name in names ?? [] {
            guard let algo = HashAlgorithm(rawValue: name) else {
                throw CopydError.badRequest("unknown hash algorithm '\(name)'")
            }
            if !algos.contains(algo) { algos.append(algo) }
        }
        return algos
    }

    static func parseHashCSV(_ csv: String) -> [HashAlgorithm] {
        (try? parseHashAlgos(csv.split(separator: ",").map(String.init))) ?? [.xxh64]
    }

    /// `frameExtensions` param (`scan`, `startJob`): the server's editable
    /// frame list, normalized; `nil` when absent (use the default list).
    static func frameExtensions(_ params: Params) -> Set<String>? {
        params.optionalStrings("frameExtensions").map(ClipDetector.normalizedExtensions)
    }

    /// A job's stored `frameExtensions` CSV (`""` = no frame formats).
    static func parseFrameCSV(_ csv: String) -> Set<String> {
        Set(csv.split(separator: ",").map(String.init))
    }

    static func parseFilter(_ object: JSONObject?) throws -> FileFilter? {
        guard let object else { return nil }
        return FileFilter(
            include: object["include"] as? [String] ?? [],
            exclude: object["exclude"] as? [String] ?? [],
            skipHidden: object["skipHidden"] as? Bool ?? true
        )
    }
}
