import CopyEngineKit
import Foundation
import GRDB
import LibraryKit

/// The headless helper's brain: owns the engine and its library, turns
/// request lines into engine calls, and turns engine events into event lines
/// (stdout) plus durable spool files (for the wildatheart server).
///
/// Wire format (`wah-copyd/1`), newline-delimited JSON:
/// - request  `{"id": <any>, "cmd": "<name>", "params": {...}}`
/// - response `{"id": <same>, "ok": true, "result": {...}}`
///            `{"id": <same>, "ok": false, "error": {"code", "message"}}`
/// - event    `{"event": "<name>", ...}` (no `id`) — unsolicited, any time.
///
/// Commands are listed in `dispatch`; see `dev-docs` in wildatheart for the
/// launcher side.
public actor CopydServer {
    public nonisolated let home: CopydHome
    public nonisolated let bundle: LibraryBundle
    public nonisolated let engine: CopyEngine
    nonisolated let refs: JobRefStore
    nonisolated let plans: PlanStore
    nonisolated let reportStore: ReportStore
    nonisolated let spool: EventSpool
    nonisolated let out: LineWriter
    nonisolated let refCache = RefCache()
    /// The bundled LGPL ffprobe, or `nil` (metadata then comes from headers only).
    public nonisolated let ffprobe: FFprobe?
    private let onShutdown: @Sendable () -> Void
    private var shuttingDown = false
    var volumeWatcher: VolumeWatcher?

    public static func open(
        home: CopydHome,
        out: LineWriter,
        config: CopyEngineConfig = CopyEngineConfig(),
        ffprobe: FFprobe? = FFprobe.locate(),
        onShutdown: @escaping @Sendable () -> Void = {}
    ) throws -> CopydServer {
        try home.createDirectories()
        let bundle = FileManager.default.fileExists(atPath: home.libraryURL.path)
            ? try LibraryBundle.open(url: home.libraryURL)
            : try LibraryBundle.create(at: home.libraryURL)

        let router = EventRouter()
        var engineConfig = config
        let upstreamSink = config.eventSink
        engineConfig.eventSink = { event in
            upstreamSink?(event)
            router.route(event)
        }
        let server = try CopydServer(
            home: home, bundle: bundle, engine: CopyEngine(bundle: bundle, config: engineConfig),
            out: out, ffprobe: ffprobe, onShutdown: onShutdown
        )
        router.set { [weak server] event in server?.handleEngineEvent(event) }
        return server
    }

    private init(
        home: CopydHome, bundle: LibraryBundle, engine: CopyEngine, out: LineWriter,
        ffprobe: FFprobe?, onShutdown: @escaping @Sendable () -> Void
    ) throws {
        self.ffprobe = ffprobe
        self.home = home
        self.bundle = bundle
        self.engine = engine
        self.out = out
        self.refs = try JobRefStore(dbPool: bundle.dbPool)
        self.plans = try PlanStore(dbPool: bundle.dbPool)
        self.reportStore = try ReportStore(dbPool: bundle.dbPool)
        self.spool = EventSpool(directory: home.spool)
        self.onShutdown = onShutdown
    }

    // MARK: - Lifecycle

    /// Crash recovery + durable-queue restore, then announces readiness.
    /// Jobs found mid-run are left `.paused` (the client decides whether to
    /// resume); jobs that were merely queued are re-queued automatically.
    @discardableResult
    public func startup(watchVolumes: Bool = true) async throws -> JSONObject {
        let purged = try await engine.purgeStagingJobs()
        let recovered = try await engine.recoverInterruptedJobs()
        let requeued = try await engine.requeueScheduledJobs()
        if watchVolumes {
            volumeWatcher = VolumeWatcher(server: self)
        }
        // Buffer budget shrinks under system memory pressure (see BufferPool);
        // tell the client so the UI can explain a slowdown.
        let out = out
        let pool = BufferPool.shared
        pool.addPressureObserver { level in
            out.send([
                "event": "memoryPressure", "level": level.rawValue,
                "bufferBudgetBytes": pool.budgetBytes,
            ])
        }
        let ready: JSONObject = [
            "event": "ready",
            "protocol": CopydVersion.protocolVersion,
            "version": CopydVersion.current,
            "home": home.root.path,
            "spool": home.spool.path,
            "recoveredJobIds": recovered,
            "requeuedJobIds": requeued,
            "purgedStagingJobIds": purged,
            "ffprobe": ffprobe?.executable.path ?? NSNull(),
        ]
        out.send(ready)
        return ready
    }

    /// Pauses every running/queued job (cooperatively — in-flight files stop
    /// between chunks), then calls `onShutdown`. Used for the `shutdown`
    /// command, stdin EOF (launcher gone) and SIGTERM.
    public func shutdown(reason: String) async {
        guard !shuttingDown else { return }
        shuttingDown = true
        let active = (try? await bundle.dbPool.read { db in
            try CopyJobRecord
                .filter([JobState.running.rawValue, JobState.scheduled.rawValue].contains(Column("state")))
                .fetchAll(db)
        }) ?? []
        for job in active {
            await engine.pause(jobId: job.id)
        }
        out.send(["event": "shutdown", "reason": reason, "pausedJobIds": active.map(\.id)])
        onShutdown()
    }

    // MARK: - Request handling

    /// Handles one request line and writes exactly one response line.
    public func handle(line: String) async {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var requestId: Any = NSNull()
        do {
            let request = try JSONLine.decode(trimmed)
            requestId = request["id"] ?? NSNull()
            guard let cmd = request["cmd"] as? String else {
                throw CopydError.badRequest("missing 'cmd'")
            }
            let params = Params(request["params"] as? JSONObject ?? [:])
            let result = try await dispatch(cmd: cmd, params: params)
            out.send(["id": requestId, "ok": true, "result": result])
        } catch {
            let copydError = (error as? CopydError) ?? Self.wrap(error)
            out.send([
                "id": requestId, "ok": false,
                "error": ["code": copydError.code, "message": copydError.message],
            ])
        }
    }

    private static func wrap(_ error: Error) -> CopydError {
        if let engineError = error as? CopyEngineError {
            switch engineError {
            case let .jobNotFound(id): return .notFound("job \(id)")
            case let .jobNotPaused(id): return .invalidState("job \(id) is not paused, suspended or failed")
            case let .assetNotFound(id): return .notFound("asset \(id)")
            case let .manifestNotFound(path): return .notFound("manifest \(path)")
            }
        }
        return .failed(String(describing: error))
    }

    func dispatch(cmd: String, params: Params) async throws -> JSONObject {
        switch cmd {
        case "hello": return hello()
        case "status": return try await status()
        case "scan": return try await scan(params)
        case "group": return try await group(params)
        case "startJob": return try await startJob(params)
        case "pause": return try await control(params) { await $0.pause(jobId: $1) }
        case "cancel": return try await control(params) { await $0.cancel(jobId: $1) }
        case "resume": return try await control(params) { try await $0.resume(jobId: $1) }
        case "retry": return try await control(params) { try await $0.retry(jobId: $1) }
        case "moveJob": return try await moveJob(params)
        case "rerun": return try await rerun(params)
        case "verify": return try await verify(params)
        case "mhlVerify": return try await mhlVerify(params)
        case "jobs": return try await jobs(params)
        case "job": return try await job(params)
        case "transferLog": return try await transferLog(params)
        case "probe": return try await probe(params)
        case "report": return try await report(params)
        case "shutdown":
            Task { await self.shutdown(reason: "requested") }
            return ["shuttingDown": true]
        default:
            throw CopydError.unknownCommand(cmd)
        }
    }
}

/// Late-bound hop from the engine's event sink (created before the server
/// exists) to the server.
final class EventRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (EngineEvent) -> Void)?

    func set(_ handler: @escaping @Sendable (EngineEvent) -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func route(_ event: EngineEvent) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(event)
    }
}

/// Cache of each job's client ref fields, read on every progress event.
final class RefCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: JSONObject] = [:]

    func fields(jobId: String, load: () -> JSONObject) -> JSONObject {
        lock.lock()
        if let hit = cache[jobId] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let loaded = load()
        lock.lock()
        cache[jobId] = loaded
        lock.unlock()
        return loaded
    }

    func invalidate(jobId: String) {
        lock.lock()
        cache[jobId] = nil
        lock.unlock()
    }
}
