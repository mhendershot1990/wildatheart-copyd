import Foundation

/// Buffered text output to a file handle (~256 KiB writes).
struct TextSink {
    let handle: FileHandle
    private var pending = Data()

    init(handle: FileHandle) {
        self.handle = handle
    }

    mutating func write(_ text: String) throws {
        pending.append(contentsOf: Array(text.utf8))
        if pending.count >= 256 * 1024 { try flush() }
    }

    mutating func flush() throws {
        guard !pending.isEmpty else { return }
        try handle.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
    }

    /// Creates `url`, runs `body` with a sink on it, flushes and closes.
    static func writing(to url: URL, _ body: (inout TextSink) throws -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CopydError.failed("cannot create \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var sink = TextSink(handle: handle)
        try body(&sink)
        try sink.flush()
    }
}

/// CSV: one row per copy task (every file in scope), streamed page by page.
///
/// Columns: `targetPath, sourcePath, fileName, sizeBytes, state, attempt,
/// failureKind, error, mediaKind, clip, format, codec, resolution, fps,
/// durationSeconds, durationFrames, startTimecode, reel, camera,
/// metadataStatus, <one per job hash algorithm>, verifiedCopies`, then per
/// destination `state@<root>`, `path@<root>` and `xxh64@<root>` (blank where
/// the plan doesn't send the file).
enum JobReportCSV {
    static func write(source: JobReportSource, summary: ReportSummary, to url: URL) throws {
        var header = [
            "targetPath", "sourcePath", "fileName", "sizeBytes", "state", "attempt", "failureKind", "error",
            "mediaKind", "clip", "format", "codec", "resolution", "fps", "durationSeconds", "durationFrames",
            "startTimecode", "reel", "camera", "metadataStatus",
        ]
        header += summary.hashAlgos
        header.append("verifiedCopies")
        for dest in summary.destinations {
            header += ["state@\(dest.rootPath)", "path@\(dest.rootPath)", "xxh64@\(dest.rootPath)"]
        }

        try TextSink.writing(to: url) { sink in
            try sink.write(line(header))
            try source.forEachFile { rows in
                for row in rows {
                    let m = row.metadata
                    var fields: [String] = [
                        row.targetPath, row.relativePath, row.fileName, String(row.sizeBytes), row.state,
                        String(row.attempt), row.failureKind ?? "", row.errorMessage ?? "", row.mediaKind ?? "",
                        row.clipName ?? "", m?.format ?? "", m?.codec ?? "", m?.resolution ?? "", m?.fpsText ?? "",
                        m?.durationSeconds.map { String($0) } ?? "", m?.frames.map(String.init) ?? "",
                        m?.startTimecode ?? "", m?.reelName ?? "", m?.cameraModel ?? "", m?.status ?? "",
                    ]
                    fields += summary.hashAlgos.map { row.hashes[$0] ?? "" }
                    fields.append(String(row.verifiedCopies))
                    for dest in summary.destinations {
                        let state = row.destinations[dest.id]
                        fields += [state?.state ?? "", state?.targetPath ?? "", state?.xxh64 ?? ""]
                    }
                    try sink.write(line(fields))
                }
                return true
            }
        }
    }

    static func line(_ fields: [String]) -> String {
        fields.map(quote).joined(separator: ",") + "\r\n"
    }

    /// RFC 4180 quoting.
    static func quote(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

/// Avid Log Exchange: one row per media item (clip, or loose video/audio
/// file), streamed from a cursor. Tab-delimited `Heading` / `Column` /
/// `Data` sections.
///
/// - `FPS` and `VIDEO_FORMAT` (heading) come from the items' probed metadata
///   (see `ALEHeading` for what happens when they disagree or are unknown).
///   Per-row durations use each item's own frame rate; when it is unknown
///   the duration/end cells stay blank rather than assuming one.
/// - `Tape` is the probed reel name, else the card's reel, else the job label.
/// - `Source File` is the path under the destination root (the target path
///   for planned jobs), `End` is exclusive (Start + Duration, non-drop
///   timecode only).
enum JobReportALE {
    static let columns = [
        "Name", "Tape", "Start", "End", "Duration", "Source File", "Codec", "Resolution", "Frame Rate",
        "Camera", "Files", "Copy Status",
    ]

    static func write(source: JobReportSource, summary: ReportSummary, to url: URL) throws {
        // One pass over the items (clips + loose media, not files) for the heading.
        var heading = ALEHeading()
        try source.forEachMediaItem { item in heading.add(item.metadata) }
        let defaultTape = summary.asset?.reelName ?? summary.job.label

        try TextSink.writing(to: url) { sink in
            try sink.write("""
                Heading
                FIELD_DELIM\tTABS
                VIDEO_FORMAT\t\(heading.videoFormat)
                AUDIO_FORMAT\t48khz
                FPS\t\(heading.fps)

                Column
                \(columns.joined(separator: "\t"))

                Data

                """)
            try source.forEachMediaItem { item in
                let m = item.metadata
                var duration = "", end = ""
                if let fps = m?.fpsValue, let frames = m?.frames {
                    duration = ReportFormatting.timecode(frames: frames, fps: fps)
                    if let start = m?.startTimecode, let startFrames = ReportFormatting.frames(timecode: start, fps: fps) {
                        end = ReportFormatting.timecode(frames: startFrames + frames, fps: fps)
                    }
                }
                let tape: String = m?.reelName ?? defaultTape
                let start: String = m?.startTimecode ?? ""
                let codec: String = m?.codec ?? ""
                let resolution: String = m?.resolution ?? ""
                let fps: String = m?.fpsText ?? ""
                let camera: String = m?.cameraModel ?? ""
                let cells: [String] = [
                    item.name, tape, start, end, duration, item.targetPath, codec, resolution, fps, camera,
                    String(item.files), item.statusText,
                ]
                try sink.write(cells.map(clean).joined(separator: "\t") + "\n")
            }
        }
    }

    /// Tabs/newlines would break the row.
    private static func clean(_ cell: String) -> String {
        cell.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}

/// The ALE `Heading`'s `FPS` and `VIDEO_FORMAT`, which apply to the whole
/// file, chosen from the items' probed metadata:
///
/// - Every item with a known frame rate / picture height votes; the value
///   most items share wins. A tie goes to the value seen first (report
///   order: target folder, then path), so the result is deterministic.
///   Items that disagree keep their own rate in the row's `Frame Rate`
///   column and their own durations, so nothing per clip is lost.
/// - No item with a frame rate (ARRIRAW/EXR frames, audio-only cards):
///   `FPS` is `24`, the film default, because Avid and Resolve expect the
///   field filled; no duration in the file is computed from it.
/// - No item with a picture height (audio only): `VIDEO_FORMAT` is `1080`.
///   Heights other than 480/486 (NTSC), 576 (PAL), 720 and 1080 are `CUSTOM`.
struct ALEHeading {
    static let defaultFPS = "24"
    static let defaultVideoFormat = "1080"

    private var fpsVotes: [String: Int] = [:]
    private var fpsOrder: [String] = []
    private var heightVotes: [Int: Int] = [:]
    private var heightOrder: [Int] = []

    mutating func add(_ metadata: ReportMetadata?) {
        add(fps: metadata?.fpsText, height: metadata?.height)
    }

    mutating func add(fps: String?, height: Int?) {
        if let fps {
            if fpsVotes[fps] == nil { fpsOrder.append(fps) }
            fpsVotes[fps, default: 0] += 1
        }
        if let height, height > 0 {
            if heightVotes[height] == nil { heightOrder.append(height) }
            heightVotes[height, default: 0] += 1
        }
    }

    var fps: String { Self.winner(fpsOrder, fpsVotes) ?? Self.defaultFPS }

    var videoFormat: String {
        switch Self.winner(heightOrder, heightVotes) {
        case nil: return Self.defaultVideoFormat
        case 480?, 486?: return "NTSC"
        case 576?: return "PAL"
        case 720?: return "720"
        case 1080?: return "1080"
        default: return "CUSTOM"
        }
    }

    /// Most votes; on a tie the first seen wins (strict `>`).
    private static func winner<T: Hashable>(_ order: [T], _ votes: [T: Int]) -> T? {
        var best: T?
        for value in order where best == nil || votes[value, default: 0] > votes[best!, default: 0] {
            best = value
        }
        return best
    }
}
