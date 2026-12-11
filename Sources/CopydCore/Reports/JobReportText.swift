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
/// destination `state@<root>` and `xxh64@<root>`.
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
            header += ["state@\(dest.rootPath)", "xxh64@\(dest.rootPath)"]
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
                        fields += [state?.state ?? "", state?.xxh64 ?? ""]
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
/// - `FPS` (heading) and per-row durations come from the probed metadata;
///   when a frame rate is unknown the duration/end cells stay blank rather
///   than assuming one.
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
        // Heading values from the first item that has them (bounded scan).
        var headingFPS: Double?
        var headingHeight: Int?
        try source.forEachMediaItem(limit: 200) { item in
            if headingFPS == nil { headingFPS = item.metadata?.fpsValue }
            if headingHeight == nil { headingHeight = item.metadata?.height }
        }
        let videoFormat: String
        switch headingHeight {
        case 720?: videoFormat = "720"
        case 486?: videoFormat = "NTSC"
        case 576?: videoFormat = "PAL"
        case nil, 1080?: videoFormat = "1080"
        default: videoFormat = "CUSTOM"
        }
        let defaultTape = summary.asset?.reelName ?? summary.job.label

        try TextSink.writing(to: url) { sink in
            try sink.write("""
                Heading
                FIELD_DELIM\tTABS
                VIDEO_FORMAT\t\(videoFormat)
                AUDIO_FORMAT\t48khz
                FPS\t\(headingFPS.map(ReportFormatting.fps) ?? "")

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
