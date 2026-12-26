import CoreGraphics
import CoreText
import Foundation

/// The offload report PDF (US Letter, landscape), drawn with CoreGraphics +
/// CoreText only, so it renders headlessly.
///
/// Sections, in order:
/// 1. **Summary** — job, source/card, scope, timing and throughput, file and
///    byte totals, hash algorithms, verify mode, metadata coverage, and every
///    destination with its status, verified/failed counts and ASC-MHL
///    generation files.
/// 2. **Failures** — failed files with failure kind and error (first
///    `failureLimit`).
/// 3. **Clips & media** — one row per clip (RED clip, image sequence) or
///    loose video/audio file: target path, files, size, format/codec,
///    resolution, fps, duration, start TC, reel, copy status (first
///    `mediaLimit`).
/// 4. **Folders** — per target folder + card directory: files, size, done,
///    failed (first `folderLimit`).
/// 5. **Files** — every file with xxh64 and per-destination state, but only
///    when the scope has at most `fileListLimit` files. Larger jobs get the
///    per-clip and per-folder summaries instead; the CSV always lists every
///    file.
///
/// The limits keep a 250k-file report to ~100 pages and bounded memory; a
/// note on the page says when a section was cut short.
enum JobReportPDF {
    struct Limits: Sendable {
        var fileListLimit = 2_000
        var mediaLimit = 2_500
        var folderLimit = 1_000
        var failureLimit = 200
    }

    static func write(source: JobReportSource, summary: ReportSummary, limits: Limits = Limits(), to url: URL) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: Page.width, height: Page.height)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw CopydError.failed("cannot create PDF at \(url.path)")
        }
        var page = Page(context: context, footer: "\(summary.title) — wah-copyd \(CopydVersion.current)")
        defer { context.closePDF() }

        drawSummary(&page, summary: summary)

        // Failures
        if summary.failed > 0 {
            let failures = try source.failures(limit: limits.failureLimit)
            page.section("Failures (\(summary.failed))")
            let columns: [Page.Column] = [
                .init("Path", 330), .init("Kind", 110), .init("Attempt", 45), .init("Error", 235),
            ]
            page.tableHeader(columns)
            for row in failures {
                page.tableRow(columns, [row.targetPath, row.failureKind ?? "", String(row.attempt), row.errorMessage ?? ""])
            }
            if summary.failed > failures.count {
                page.note("… \(summary.failed - failures.count) more failed files — see the CSV.")
            }
        }

        // Clips & media
        let mediaCount = try source.mediaItemCount()
        if mediaCount > 0 {
            page.section("Clips & media (\(mediaCount))")
            let columns: [Page.Column] = [
                .init("Clip / file", 120), .init("Target path", 170), .init("Files", 34, right: true),
                .init("Size", 52, right: true), .init("Codec", 62), .init("Resolution", 58), .init("FPS", 36),
                .init("Duration", 50), .init("Start TC", 56), .init("Reel", 40), .init("Status", 42),
            ]
            page.tableHeader(columns)
            try source.forEachMediaItem(limit: limits.mediaLimit) { item in
                let m = item.metadata
                var duration = ""
                if let fps = m?.fpsValue, let frames = m?.frames {
                    duration = ReportFormatting.timecode(frames: frames, fps: fps)
                } else if let seconds = m?.durationSeconds {
                    duration = ReportFormatting.duration(seconds: seconds)
                }
                let codec = [m?.format, m?.codec].compactMap { $0 }.reduce(into: [String]()) { list, value in
                    if !list.contains(value) { list.append(value) }
                }.joined(separator: "/")
                page.tableRow(columns, [
                    item.name, item.targetPath, String(item.files), ReportFormatting.bytes(item.bytes), codec,
                    m?.resolution ?? "", m?.fpsText ?? "", duration, m?.startTimecode ?? "", m?.reelName ?? "",
                    item.statusText,
                ])
            }
            if mediaCount > limits.mediaLimit {
                page.note("… \(mediaCount - limits.mediaLimit) more clips/media files — see the CSV or ALE.")
            }
        }

        // Folders
        let (folders, folderTotal) = try source.folders(limit: limits.folderLimit)
        if !folders.isEmpty {
            page.section("Folders (\(folderTotal))")
            let columns: [Page.Column] = [
                .init("Folder", 430), .init("Files", 60, right: true), .init("Size", 80, right: true),
                .init("Done", 75, right: true), .init("Failed", 75, right: true),
            ]
            page.tableHeader(columns)
            for folder in folders {
                page.tableRow(columns, [
                    folder.path, String(folder.files), ReportFormatting.bytes(folder.bytes), String(folder.done),
                    String(folder.failed),
                ])
            }
            if folderTotal > folders.count {
                page.note("… \(folderTotal - folders.count) more folders — see the CSV.")
            }
        }

        // Files
        if summary.files <= limits.fileListLimit, summary.files > 0 {
            page.section("Files (\(summary.files))")
            var columns: [Page.Column] = [
                .init("Path", 330), .init("Size", 60, right: true), .init("xxh64", 110), .init("State", 50),
            ]
            let destWidth: CGFloat = 45
            let room = Int((Page.contentWidth - columns.reduce(0) { $0 + $1.width }) / destWidth)
            let shown = Array(summary.destinations.prefix(room))
            for index in shown.indices { columns.append(.init("Dest \(index + 1)", destWidth)) }
            page.tableHeader(columns)
            try source.forEachFile { rows in
                for row in rows {
                    var cells = [row.targetPath, ReportFormatting.bytes(row.sizeBytes), row.hashes["xxh64"] ?? "—", row.state]
                    cells += shown.map { dest in
                        switch row.destinations[dest.id]?.state {
                        case "verified"?: return "OK"
                        case "failed"?: return "FAIL"
                        case let state?: return state
                        case nil: return "—"
                        }
                    }
                    page.tableRow(columns, cells)
                }
                return true
            }
        } else if summary.files > limits.fileListLimit {
            page.section("Files")
            page.note("\(summary.files) files — too many to list here; this report summarises them per clip and per folder.")
            page.note("Every file, with its checksums and per-destination state, is in the CSV report.")
        }

        page.finish()
    }

    private static func drawSummary(_ page: inout Page, summary: ReportSummary) {
        let job = summary.job
        page.title("Offload Report")
        page.line(summary.title, font: Page.heading)
        page.gap(4)

        var lines: [(String, String)] = [
            ("Job", "\(job.label)  (\(job.id))"),
            ("State", job.state.rawValue + (job.errorSummary.map { " — \($0)" } ?? "")),
            ("Mode", job.mode.rawValue),
            ("Source", job.sourcePath),
        ]
        if let asset = summary.asset {
            var card = asset.name
            if let vendor = asset.cameraVendor { card += "  [\(vendor.rawValue)]" }
            if let reel = asset.reelName { card += "  reel \(reel)" }
            lines.append(("Card", card))
        }
        if let ref = summary.externalRef { lines.append(("Reference", ref)) }
        switch summary.scope {
        case .job:
            if summary.targetFolders > 0 { lines.append(("Target folders", String(summary.targetFolders))) }
        case let .folder(base):
            lines.append(("Scope", base.map { "target folder \($0)" } ?? "destination root"))
        }
        if let started = job.startedAt { lines.append(("Started", ReportFormatting.timestamp.string(from: started))) }
        if let finished = job.finishedAt {
            var text = ReportFormatting.timestamp.string(from: finished)
            if let started = job.startedAt {
                let seconds = finished.timeIntervalSince(started)
                text += "  (\(ReportFormatting.duration(seconds: seconds))"
                if seconds > 0, summary.doneBytes > 0 {
                    text += ", \(ReportFormatting.bytes(Int64(Double(summary.doneBytes) / seconds)))/s"
                }
                text += ")"
            }
            lines.append(("Finished", text))
        }
        lines.append(("Files", "\(summary.done) done, \(summary.failed) failed, \(summary.pending) pending — \(summary.files) total"))
        lines.append(("Size", "\(ReportFormatting.bytes(summary.doneBytes)) of \(ReportFormatting.bytes(summary.bytes))"))
        if summary.clips > 0 { lines.append(("Clips", String(summary.clips))) }
        lines.append(("Checksums", summary.hashAlgos.joined(separator: ", ")))
        lines.append(("Verify mode", job.verifyMode.rawValue))
        if !summary.metadataCounts.isEmpty {
            let counts = summary.metadataCounts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }
            lines.append(("Clip metadata", counts.joined(separator: ", ")))
        }
        lines.append(("Generated", "\(ReportFormatting.timestamp.string(from: Date())) on \(ProcessInfo.processInfo.hostName)"))
        for (label, value) in lines { page.keyValue(label, value) }

        page.section("Destinations (\(summary.destinations.count))")
        for (index, dest) in summary.destinations.enumerated() {
            page.keyValue("Dest \(index + 1)", dest.rootPath)
            var status = "\(dest.status) — \(dest.verifiedFiles) verified (\(ReportFormatting.bytes(dest.verifiedBytes)))"
            if dest.unverifiedFiles > 0 {
                status += ", \(dest.unverifiedFiles) copied, not verified (\(ReportFormatting.bytes(dest.unverifiedBytes)))"
            }
            if dest.failedFiles > 0 { status += ", \(dest.failedFiles) failed" }
            page.keyValue("", status)
            for generation in dest.mhlGenerations { page.keyValue("", "ASC-MHL: \(generation)") }
        }
    }
}

/// A cursor over landscape pages: starts new pages as rows run out.
struct Page {
    static let width: CGFloat = 792
    static let height: CGFloat = 612
    static let margin: CGFloat = 36
    static var contentWidth: CGFloat { width - margin * 2 }

    static let titleFont = CTFontCreateWithName("Helvetica-Bold" as CFString, 18, nil)
    static let heading = CTFontCreateWithName("Helvetica-Bold" as CFString, 11, nil)
    static let body = CTFontCreateWithName("Helvetica" as CFString, 9, nil)
    static let label = CTFontCreateWithName("Helvetica-Bold" as CFString, 9, nil)
    static let small = CTFontCreateWithName("Helvetica" as CFString, 7, nil)
    static let tableHeaderFont = CTFontCreateWithName("Menlo-Bold" as CFString, 6.5, nil)
    static let tableFont = CTFontCreateWithName("Menlo" as CFString, 6.5, nil)
    /// Menlo advance ≈ 0.602 em.
    static let tableCharWidth: CGFloat = 6.5 * 0.602

    struct Column {
        var title: String
        var width: CGFloat
        var right: Bool
        init(_ title: String, _ width: CGFloat, right: Bool = false) {
            self.title = title
            self.width = width
            self.right = right
        }
    }

    let context: CGContext
    let footer: String
    private(set) var number = 0
    private var y: CGFloat = 0
    private var open = false
    private var header: [Column]?

    init(context: CGContext, footer: String) {
        self.context = context
        self.footer = footer
    }

    private mutating func ensure(_ height: CGFloat) {
        if !open || y - height < Self.margin + 14 {
            newPage()
        }
    }

    private mutating func newPage() {
        if open { endPage() }
        context.beginPDFPage(nil)
        open = true
        number += 1
        y = Self.height - Self.margin
        if let header {
            draw(header.map(\.title), columns: header, font: Self.tableHeaderFont)
        }
    }

    private mutating func endPage() {
        Self.text("\(footer)    page \(number)", font: Self.small, at: CGPoint(x: Self.margin, y: Self.margin - 16), in: context)
        context.endPDFPage()
        open = false
    }

    mutating func finish() {
        if !open { newPage() }
        endPage()
    }

    mutating func title(_ text: String) {
        ensure(24)
        y -= 18
        Self.text(text, font: Self.titleFont, at: CGPoint(x: Self.margin, y: y), in: context)
        y -= 8
    }

    mutating func line(_ text: String, font: CTFont = Page.body) {
        ensure(14)
        y -= 12
        Self.text(Self.fit(text, font: font, width: Self.contentWidth), font: font, at: CGPoint(x: Self.margin, y: y), in: context)
    }

    mutating func gap(_ height: CGFloat) { y -= height }

    mutating func keyValue(_ key: String, _ value: String) {
        ensure(13)
        y -= 12
        Self.text(key, font: Self.label, at: CGPoint(x: Self.margin, y: y), in: context)
        Self.text(Self.fit(value, font: Self.body, width: Self.contentWidth - 100), font: Self.body,
                  at: CGPoint(x: Self.margin + 100, y: y), in: context)
    }

    mutating func section(_ title: String) {
        header = nil
        ensure(50)  // keep a heading with at least a few rows
        y -= 18
        Self.text(title, font: Self.heading, at: CGPoint(x: Self.margin, y: y), in: context)
        y -= 4
    }

    mutating func note(_ text: String) {
        ensure(12)
        y -= 11
        Self.text(Self.fit(text, font: Self.small, width: Self.contentWidth), font: Self.small,
                  at: CGPoint(x: Self.margin, y: y), in: context)
    }

    mutating func tableHeader(_ columns: [Column]) {
        ensure(20)
        header = columns
        draw(columns.map(\.title), columns: columns, font: Self.tableHeaderFont)
    }

    mutating func tableRow(_ columns: [Column], _ cells: [String]) {
        if !open || y - 9 < Self.margin + 14 { newPage() }
        draw(cells, columns: columns, font: Self.tableFont)
    }

    private mutating func draw(_ cells: [String], columns: [Column], font: CTFont) {
        y -= 9
        var x = Self.margin
        for (column, cell) in zip(columns, cells) {
            let maxChars = max(2, Int((column.width - 4) / Self.tableCharWidth))
            let text = ReportFormatting.truncateMiddle(cell, max: maxChars)
            var origin = CGPoint(x: x, y: y)
            if column.right {
                origin.x = x + column.width - 4 - CGFloat(text.count) * Self.tableCharWidth
            }
            Self.text(text, font: font, at: origin, in: context)
            x += column.width
        }
    }

    // MARK: Text

    static func text(_ string: String, font: CTFont, at point: CGPoint, in context: CGContext) {
        guard !string.isEmpty,
              let attributed = CFAttributedStringCreate(nil, string as CFString, [kCTFontAttributeName: font] as CFDictionary)
        else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        context.saveGState()
        context.textPosition = point
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// Middle-truncates `string` until it fits `width` in `font`.
    static func fit(_ string: String, font: CTFont, width: CGFloat) -> String {
        func measure(_ text: String) -> CGFloat {
            guard let attributed = CFAttributedStringCreate(nil, text as CFString, [kCTFontAttributeName: font] as CFDictionary)
            else { return 0 }
            return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil))
        }
        var text = string
        var limit = string.count
        while measure(text) > width, limit > 8 {
            limit = Int(Double(limit) * 0.9)
            text = ReportFormatting.truncateMiddle(string, max: limit)
        }
        return text
    }
}
