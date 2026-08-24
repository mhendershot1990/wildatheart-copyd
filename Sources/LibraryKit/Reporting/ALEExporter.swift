import Foundation

/// Writes an Avid Log Exchange (ALE) file for one asset — asset scope only,
/// per the milestone spec (a job's per-destination copy tasks have no
/// natural ALE row shape). Tab-delimited, three sections in a fixed order:
/// `Heading` (file-level metadata), `Column` (the column names), `Data` (one
/// row per clip, then one row per loose video/audio file). Deterministic
/// given a deterministic row order — the underlying `clipsPage`/`filesPage`
/// queries are already ordered by `(name, id)`/`(fileName, id)`.
///
/// Simplest-option choices, noted:
/// - `FPS` is left blank: nothing in the schema records a per-asset frame
///   rate, so there's nothing honest to put there.
/// - `Duration` is computed from `frameCount` (clips) or `durationSec`
///   (loose files) formatted `HH:MM:SS:FF`, assuming 24fps when the real
///   rate is unknown — per the milestone's explicit note to make that
///   assumption rather than leave `Duration` blank.
/// - `Source File` is the clip's `directoryPath` for a clip row, or the
///   file's `relativePath` for a loose-file row — the closest analogous
///   "where this lives" field either row type actually has.
public enum ALEExporter {
    public static func export(assetId: String, dataSource: ReportDataSource, to url: URL) throws {
        let report = try dataSource.assetReport(assetId: assetId)
        let tape = report.asset.reelName ?? ""

        var lines: [String] = []
        lines.append("Heading")
        lines.append("FIELD_DELIM\tTABS")
        lines.append("VIDEO_FORMAT\t1080")
        lines.append("FPS\t")
        lines.append("AUDIO_FORMAT\t48kHz")
        lines.append("TAPE\t\(tape)")
        lines.append("")
        lines.append("Column")
        lines.append("Name\tTape\tSource File\tStart\tDuration\tCodec\tResolution")
        lines.append("")
        lines.append("Data")

        try dataSource.forEachAssetClip(assetId: assetId, batchSize: 500) { clips in
            for clip in clips {
                let duration = timecodeDuration(fromFrameCount: clip.frameCount)
                lines.append([clip.name, tape, clip.directoryPath, "", duration, "", ""].joined(separator: "\t"))
            }
        }
        try dataSource.forEachAssetFileRow(assetId: assetId, batchSize: 500) { rows in
            for row in rows {
                // Clip members are already represented by their clip's row
                // above; only loose video/audio files get their own row.
                guard row.clipName == nil, row.mediaKind == "video" || row.mediaKind == "audio" else { continue }
                let duration = row.durationSec.map { timecodeDuration(fromSeconds: $0) } ?? ""
                lines.append(
                    [row.fileName, tape, row.relativePath, row.timecode ?? "", duration, row.codec ?? "", row.resolution ?? ""]
                        .joined(separator: "\t")
                )
            }
        }

        let content = lines.joined(separator: "\n") + "\n"
        try content.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    // MARK: - Timecode formatting (24fps assumption, per this type's doc)

    private static let assumedFPS = 24

    private static func timecodeDuration(fromFrameCount frameCount: Int) -> String {
        formatFrames(frameCount)
    }

    private static func timecodeDuration(fromSeconds seconds: Double) -> String {
        formatFrames(Int((seconds * Double(assumedFPS)).rounded()))
    }

    private static func formatFrames(_ totalFrames: Int) -> String {
        let ff = totalFrames % assumedFPS
        let totalSeconds = totalFrames / assumedFPS
        let ss = totalSeconds % 60
        let mm = (totalSeconds / 60) % 60
        let hh = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
    }
}
