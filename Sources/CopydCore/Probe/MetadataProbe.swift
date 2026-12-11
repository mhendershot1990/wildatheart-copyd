import CopyEngineKit
import Foundation
import GRDB
import ImageIO
import LibraryKit

/// Probes a finished job's media and writes a `wah-metadata/1` NDJSON file —
/// what the launcher uploads to `POST /offloads/{uuid}/clip-metadata`
/// (replacing OffShoot's Clip Awareness).
///
/// - Runs against the **first verified destination** of each file (so the
///   card can be ejected), or the source for index jobs.
/// - One record per **media item**: every video/audio file, except that a RED
///   clip is probed once (its first `.R3D` segment, with the segment count)
///   and an image sequence once (its first frame, with the frame range).
///   Standalone stills get dimensions from ImageIO's header read only.
/// - At most `concurrency` ffprobe processes at a time, each with a timeout.
///
/// Records: `{"path", "clip"?, "format", "status", "source", "fields": {...},
/// "segments"?, "sequence"?, "sidecar"?, "error"?}` where `status` is
/// `extracted | partial | unsupported | failed` and `source` is
/// `wah_probe | header | image_header`. Header line first, summary last.
public struct MetadataProbe: Sendable {
    public let dbPool: DatabasePool
    public let ffprobe: FFprobe?
    public var concurrency = 2

    public init(dbPool: DatabasePool, ffprobe: FFprobe?, concurrency: Int = 2) {
        self.dbPool = dbPool
        self.ffprobe = ffprobe
        self.concurrency = max(1, concurrency)
    }

    public struct Summary: Sendable {
        public var url: URL
        public var counts: [String: Int]
        public var json: JSONObject {
            ["metadataPath": url.path, "counts": counts, "records": counts.values.reduce(0, +)]
        }
    }

    struct Item: Sendable {
        var relativePath: String
        var probeURL: URL
        var kind: MediaKind
        var clipName: String?
        var clipType: ClipType?
        var segments: Int?
        var sequence: (first: Int?, last: Int?, frames: Int)?
    }

    public func run(jobId: String, to url: URL, extraHeader: JSONObject = [:]) async throws -> Summary {
        let items = try collectItems(jobId: jobId)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var buffer = BufferedLines(handle: handle)

        var header: JSONObject = [
            "schema": CopydVersion.metadataSchema, "jobId": jobId, "probedAt": JSONLine.timestamp(Date()),
            "ffprobe": ffprobe?.version() ?? NSNull(),
        ]
        for (key, value) in extraHeader { header[key] = value }
        try buffer.append(header)

        var counts: [String: Int] = [:]
        let probe = self
        try await withThrowingTaskGroup(of: JSONObject.self) { group in
            var iterator = items.makeIterator()
            var inFlight = 0
            func startNext() {
                guard let item = iterator.next() else { return }
                inFlight += 1
                group.addTask { autoreleasepool { probe.record(for: item) } }
            }
            for _ in 0..<concurrency { startNext() }
            while inFlight > 0, let record = try await group.next() {
                inFlight -= 1
                counts[record["status"] as? String ?? "failed", default: 0] += 1
                try buffer.append(record)
                startNext()
            }
        }
        try buffer.append(["summary": counts])
        try buffer.flush()
        return Summary(url: url, counts: counts)
    }

    // MARK: - Selecting what to probe

    private func collectItems(jobId: String) throws -> [Item] {
        try dbPool.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT t.relativePath, t.targetBase, t.sourcePath, f.mediaKind, f.clipId,
                       c.name AS clipName, c.clipType, c.frameCount, c.firstFrame, c.lastFrame,
                       (SELECT d.rootPath FROM copyTaskDestination ctd
                          JOIN copyDestination d ON d.id = ctd.destinationId
                         WHERE ctd.taskId = t.id AND ctd.state = 'verified'
                         ORDER BY d.rowid LIMIT 1) AS verifiedRoot
                FROM copyTask t
                LEFT JOIN file f ON f.id = t.fileId
                LEFT JOIN clip c ON c.id = f.clipId
                WHERE t.jobId = ? AND t.state = 'done'
                ORDER BY t.relativePath
                """, arguments: [jobId])
            var items: [Item] = []
            var redIndex: [String: Int] = [:]   // clipId → index in items
            var sequences: Set<String> = []
            while let row = try rows.next() {
                guard let kindRaw: String = row["mediaKind"], let kind = MediaKind(rawValue: kindRaw),
                      [.video, .audio, .image].contains(kind) else { continue }
                let relativePath: String = row["relativePath"]
                let destinationPath = (row["targetBase"] as String?).map { $0 + "/" + relativePath } ?? relativePath
                let root: String? = row["verifiedRoot"]
                let url = root.map { URL(fileURLWithPath: $0).appendingPathComponent(destinationPath) }
                    ?? URL(fileURLWithPath: row["sourcePath"] as String)
                let clipId: String? = row["clipId"]
                let clipType = (row["clipType"] as String?).flatMap(ClipType.init(rawValue:))
                var item = Item(relativePath: relativePath, probeURL: url, kind: kind,
                                clipName: row["clipName"], clipType: clipType)
                switch (clipType, clipId) {
                case let (.redClip?, clipId?):
                    if let index = redIndex[clipId] {
                        items[index].segments = (items[index].segments ?? 1) + 1
                        continue
                    }
                    item.segments = 1
                    redIndex[clipId] = items.count
                case let (.imageSequence?, clipId?):
                    guard sequences.insert(clipId).inserted else { continue }
                    item.sequence = (row["firstFrame"], row["lastFrame"], row["frameCount"] ?? 0)
                default:
                    break
                }
                items.append(item)
            }
            return items
        }
    }

    // MARK: - One record

    func record(for item: Item) -> JSONObject {
        let format = FormatSniffer.sniff(url: item.probeURL)
        var record: JSONObject = ["path": item.relativePath, "format": format.rawValue]
        if let clip = item.clipName { record["clip"] = clip }
        if let segments = item.segments { record["segments"] = segments }
        if let sequence = item.sequence {
            var info: JSONObject = ["frames": sequence.frames]
            if let first = sequence.first { info["firstFrame"] = first }
            if let last = sequence.last { info["lastFrame"] = last }
            record["sequence"] = info
        }

        var fields = ProbeFields()
        var source: String?
        var error: String?

        if item.kind == .image, item.sequence == nil, !format.isRaw {
            fields = Self.imageHeader(item.probeURL)
            source = fields.isEmpty ? nil : "image_header"
        } else if let ffprobe {
            switch ffprobe.probe(item.probeURL) {
            case let .success(probed):
                fields = probed
                if item.sequence != nil {
                    // One frame of a sequence has no frame rate: ffprobe's
                    // image demuxers report their 25 fps default. Sidecars
                    // below may still supply the real rate.
                    fields.fps = nil
                    fields.durationSeconds = nil
                }
                source = fields.isEmpty ? nil : "wah_probe"
            case .failure(.timedOut):
                error = "ffprobe timed out"
            case let .failure(.failed(message)):
                error = message.isEmpty ? "ffprobe could not read the file" : message
            }
        } else {
            error = "ffprobe not available"
        }

        if format == .braw, fields.codec == nil || fields.codec == "none" { fields.codec = "braw" }
        if let sequence = item.sequence, sequence.frames > 0 { fields.durationFrames = sequence.frames }

        // RAW formats: fill gaps from sidecars / naming conventions.
        let header = Self.headerMetadata(for: item, format: format)
        if let header {
            let before = fields
            fields.fillGaps(from: header.fields)
            if source == nil, fields != before { source = "header" }
            record["sidecar"] = header.values
        }

        record["fields"] = fields.json
        record["source"] = source ?? NSNull()
        record["status"] = Self.status(fields: fields, source: source, format: format)
        if let error { record["error"] = error }
        return record
    }

    /// `extracted`: measured technical metadata (ffprobe, or an image header).
    /// `partial`: only sidecar/naming fields. `unsupported`: a RAW or unknown
    /// format nothing could read. `failed`: a normal format that wouldn't probe.
    static func status(fields: ProbeFields, source: String?, format: FileFormat) -> String {
        let measured = fields.codec != nil || fields.width != nil || fields.audioChannels != nil
        if (source == "wah_probe" || source == "image_header") && measured { return "extracted" }
        if !fields.isEmpty { return "partial" }
        return format.isRaw || format == .unknown ? "unsupported" : "failed"
    }

    private static func headerMetadata(for item: Item, format: FileFormat) -> HeaderMetadata.Sidecar? {
        let directory = item.probeURL.deletingLastPathComponent()
        let stem = item.probeURL.deletingPathExtension().lastPathComponent
        switch format {
        case .r3d:
            let clipName = item.clipName ?? stem
            var sidecar = rmdSidecar(in: directory, clipName: clipName)
                ?? HeaderMetadata.Sidecar(values: [:], fields: ProbeFields())
            if sidecar.fields.reelName == nil { sidecar.fields.reelName = HeaderMetadata.redReel(fromClipName: clipName) }
            return sidecar.fields.isEmpty && sidecar.values.isEmpty ? nil : sidecar
        case .braw:
            return HeaderMetadata.brawSidecar(at: directory.appendingPathComponent(stem + ".sidecar"))
        default:
            return nil
        }
    }

    /// `<clip>.RMD` (any case) in the clip's `.RDC` folder.
    private static func rmdSidecar(in directory: URL, clipName: String) -> HeaderMetadata.Sidecar? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard let rmd = names.first(where: { $0.lowercased() == (clipName + ".rmd").lowercased() })
            ?? names.first(where: { $0.lowercased().hasSuffix(".rmd") })
        else { return nil }
        return HeaderMetadata.rmd(at: directory.appendingPathComponent(rmd))
    }

    /// Width/height from the image header only (no decode).
    static func imageHeader(_ url: URL) -> ProbeFields {
        var fields = ProbeFields()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return fields }
        fields.width = properties[kCGImagePropertyPixelWidth] as? Int
        fields.height = properties[kCGImagePropertyPixelHeight] as? Int
        if let type = CGImageSourceGetType(source) as String? { fields.codec = type }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        fields.cameraModel = tiff?[kCGImagePropertyTIFFModel] as? String
        return fields
    }
}
