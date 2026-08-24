import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Renders `JobReportData`/`AssetReportData` (plus their streamed file rows)
/// to a US-Letter PDF via a raw `CGContext(url:mediaBox:auxiliaryInfo:)` —
/// no AppKit/`NSGraphicsContext` involved, so this works headlessly (a plain
/// `swift test` process, no window server) exactly as well as inside the
/// app. Text is drawn with individual `CTLine`s (`CoreText`) rather than a
/// full `CTFramesetter`/`CTFrame` multi-column-flow: every string this
/// renderer draws is either a single pre-wrapped line or an already-fixed-
/// width table cell, so there's no paragraph-flow layout to delegate to a
/// framesetter — `CTLine` is the simpler tool for that job and is exactly as
/// reliable off-screen.
public enum PDFReportRenderer {
    public struct Options: Sendable {
        public var includeContactSheet: Bool
        /// The library's `thumbnails/` folder — required (non-`nil`) for any
        /// image to actually show up in the contact sheet; a `nil` value (or
        /// a missing/failed-to-decode `<fileId>.heic`) simply draws the gray
        /// placeholder for that cell instead of failing the whole render.
        public var thumbnailsURL: URL?
        /// Hard cap on how many contact-sheet cells are ever rendered — 10
        /// pages x 24 cells/page by default, per the milestone spec.
        public var contactSheetCap: Int

        public init(includeContactSheet: Bool = false, thumbnailsURL: URL? = nil, contactSheetCap: Int = 240) {
            self.includeContactSheet = includeContactSheet
            self.thumbnailsURL = thumbnailsURL
            self.contactSheetCap = contactSheetCap
        }
    }

    public enum RenderError: Error, Sendable {
        case cannotCreateContext
    }

    // MARK: Layout constants

    private static let pageWidth: CGFloat = 612
    private static let pageHeight: CGFloat = 792
    private static let margin: CGFloat = 36
    private static let rowsPerPage = 55
    private static let rowHeight: CGFloat = 12
    private static let contactCols = 4
    private static let contactRows = 6

    // MARK: Fonts

    private static let titleFont = CTFontCreateWithName("Helvetica-Bold" as CFString, 20, nil)
    private static let headingFont = CTFontCreateWithName("Helvetica-Bold" as CFString, 12, nil)
    private static let bodyFont = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
    private static let smallFont = CTFontCreateWithName("Helvetica" as CFString, 8, nil)
    private static let tableHeaderFont = CTFontCreateWithName("Menlo-Bold" as CFString, 8, nil)
    private static let tableBodyFont = CTFontCreateWithName("Menlo" as CFString, 8, nil)
    private static let captionFont = CTFontCreateWithName("Helvetica" as CFString, 6, nil)

    // MARK: - Job report

    public static func renderJobReport(
        jobId: String,
        dataSource: ReportDataSource,
        context reportContext: ReportContext,
        options: Options,
        to url: URL
    ) throws {
        let data = try dataSource.jobReport(jobId: jobId)
        guard let pdf = makeContext(url: url) else { throw RenderError.cannotCreateContext }

        var pageNumber = 1
        pdf.beginPDFPage(nil)
        drawJobSummaryPage(pdf, data: data, context: reportContext)
        drawFooter(pdf, pageNumber: pageNumber)
        pdf.endPDFPage()

        let columns = jobColumns(data: data)
        var rowsOnPage = 0
        var yCursor: CGFloat = 0

        func startTablePage() {
            pageNumber += 1
            pdf.beginPDFPage(nil)
            drawText("File List", font: headingFont, at: CGPoint(x: margin, y: pageHeight - margin), in: pdf)
            yCursor = pageHeight - margin - 20
            drawTableHeaderRow(pdf, columns: columns, y: yCursor)
            yCursor -= rowHeight
            rowsOnPage = 0
        }

        startTablePage()
        try dataSource.forEachJobFileRow(jobId: jobId, batchSize: 500) { rows in
            for row in rows {
                if rowsOnPage >= rowsPerPage {
                    drawFooter(pdf, pageNumber: pageNumber)
                    pdf.endPDFPage()
                    startTablePage()
                }
                drawTableRow(pdf, columns: columns, row: row, y: yCursor)
                yCursor -= rowHeight
                rowsOnPage += 1
            }
        }
        drawFooter(pdf, pageNumber: pageNumber)
        pdf.endPDFPage()

        if options.includeContactSheet {
            let (cells, truncated) = try dataSource.jobContactSheetCells(jobId: jobId, cap: options.contactSheetCap)
            drawContactSheetPages(
                pdf, cells: cells, truncated: truncated, thumbnailsURL: options.thumbnailsURL, pageNumber: &pageNumber
            )
        }

        pdf.closePDF()
    }

    // MARK: - Asset report

    public static func renderAssetReport(
        assetId: String,
        dataSource: ReportDataSource,
        context reportContext: ReportContext,
        options: Options,
        to url: URL
    ) throws {
        let data = try dataSource.assetReport(assetId: assetId)
        guard let pdf = makeContext(url: url) else { throw RenderError.cannotCreateContext }

        var pageNumber = 1
        pdf.beginPDFPage(nil)
        drawAssetSummaryPage(pdf, data: data, context: reportContext)
        drawFooter(pdf, pageNumber: pageNumber)
        pdf.endPDFPage()

        let columns = assetColumns()
        var rowsOnPage = 0
        var yCursor: CGFloat = 0

        func startTablePage() {
            pageNumber += 1
            pdf.beginPDFPage(nil)
            drawText("File List", font: headingFont, at: CGPoint(x: margin, y: pageHeight - margin), in: pdf)
            yCursor = pageHeight - margin - 20
            drawTableHeaderRow(pdf, columns: columns, y: yCursor)
            yCursor -= rowHeight
            rowsOnPage = 0
        }

        startTablePage()
        try dataSource.forEachAssetFileRow(assetId: assetId, batchSize: 500) { rows in
            for row in rows {
                if rowsOnPage >= rowsPerPage {
                    drawFooter(pdf, pageNumber: pageNumber)
                    pdf.endPDFPage()
                    startTablePage()
                }
                drawTableRow(pdf, columns: columns, row: row, y: yCursor)
                yCursor -= rowHeight
                rowsOnPage += 1
            }
        }
        drawFooter(pdf, pageNumber: pageNumber)
        pdf.endPDFPage()

        if options.includeContactSheet {
            let (cells, truncated) = try dataSource.assetContactSheetCells(assetId: assetId, cap: options.contactSheetCap)
            drawContactSheetPages(
                pdf, cells: cells, truncated: truncated, thumbnailsURL: options.thumbnailsURL, pageNumber: &pageNumber
            )
        }

        pdf.closePDF()
    }

    // MARK: - Context creation

    private static func makeContext(url: URL) -> CGContext? {
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        return CGContext(url as CFURL, mediaBox: &mediaBox, nil)
    }

    // MARK: - Summary pages

    private static func drawJobSummaryPage(_ pdf: CGContext, data: JobReportData, context: ReportContext) {
        var y = pageHeight - margin
        drawText("Offload Report", font: titleFont, at: CGPoint(x: margin, y: y), in: pdf)
        y -= 26

        var lines: [String] = [
            "\(context.appName) \(context.appVersion)",
            "Library: \(context.libraryName)",
            "Generated: \(Self.dateFormatter.string(from: context.generatedAt))",
        ]
        if let operatorName = context.operatorName, !operatorName.isEmpty {
            lines.append("Operator: \(operatorName)")
        }
        lines.append("")
        lines.append("Job: \(data.job.label)")
        lines.append("Mode: \(data.job.mode.rawValue)")
        var source = "Source: \(data.job.sourcePath)"
        if let asset = data.asset {
            var badge = asset.name
            if let vendor = asset.cameraVendor { badge += " [\(vendor.rawValue)]" }
            if let reel = asset.reelName { badge += " reel \(reel)" }
            source += " (\(badge))"
        }
        lines.append(source)
        lines.append("")
        lines.append("Destinations:")
        if data.destinations.isEmpty {
            lines.append("  (none)")
        } else {
            for dest in data.destinations {
                var line = "  \(dest.rootPath) — \(dest.status.rawValue)"
                if !dest.mhlGenerationFilenames.isEmpty {
                    line += " — MHL: \(dest.mhlGenerationFilenames.joined(separator: ", "))"
                }
                lines.append(line)
            }
        }
        lines.append("")
        lines.append("Files: \(data.job.filesDone) / \(data.job.filesTotal)")
        lines.append("Bytes: \(byteString(data.job.bytesDone)) of \(byteString(data.job.bytesTotal))")
        lines.append("Hash algorithms: \(data.hashAlgos.joined(separator: ", "))")
        lines.append("Verify mode: \(data.job.verifyMode.rawValue)")
        if !data.errorTasks.isEmpty {
            lines.append("")
            let suffix = data.errorTasksTruncated ? "+ (capped)" : ""
            lines.append("Errors (\(data.errorTasks.count)\(suffix)):")
            for task in data.errorTasks.prefix(20) {
                lines.append("  \(task.relativePath): \(task.errorMessage ?? "unknown error")")
            }
            if data.errorTasks.count > 20 {
                lines.append("  … and \(data.errorTasks.count - 20) more")
            }
        }

        for line in lines {
            drawWrappedLine(pdf, line, font: bodyFont, at: CGPoint(x: margin, y: y), maxWidth: pageWidth - margin * 2)
            y -= 14
        }
    }

    private static func drawAssetSummaryPage(_ pdf: CGContext, data: AssetReportData, context: ReportContext) {
        var y = pageHeight - margin
        drawText("Offload Report", font: titleFont, at: CGPoint(x: margin, y: y), in: pdf)
        y -= 26

        var lines: [String] = [
            "\(context.appName) \(context.appVersion)",
            "Library: \(context.libraryName)",
            "Generated: \(Self.dateFormatter.string(from: context.generatedAt))",
        ]
        if let operatorName = context.operatorName, !operatorName.isEmpty {
            lines.append("Operator: \(operatorName)")
        }
        lines.append("")
        var assetLine = "Asset: \(data.asset.name)"
        if let vendor = data.asset.cameraVendor { assetLine += " [\(vendor.rawValue)]" }
        if let reel = data.asset.reelName { assetLine += " reel \(reel)" }
        lines.append(assetLine)
        lines.append("Source: \(data.asset.originPath)")
        lines.append("")
        lines.append("Files: \(data.aggregate.fileCount)")
        lines.append("Clips: \(data.aggregate.clipCount)")
        lines.append("Total size: \(byteString(data.aggregate.totalBytes))")
        lines.append("Hashed: \(data.aggregate.hashedCount) / \(data.aggregate.fileCount)")
        lines.append("Verified copies: \(data.aggregate.verifiedFileCount) / \(data.aggregate.fileCount)")

        for line in lines {
            drawWrappedLine(pdf, line, font: bodyFont, at: CGPoint(x: margin, y: y), maxWidth: pageWidth - margin * 2)
            y -= 14
        }
    }

    // MARK: - File table columns

    private struct Column {
        let title: String
        let width: CGFloat
        let value: (ReportFileRow) -> String
    }

    private static func jobColumns(data: JobReportData) -> [Column] {
        var columns: [Column] = [
            Column(title: "Path", width: 280) { truncateMiddle($0.relativePath, max: 44) },
            Column(title: "Size", width: 70) { byteString($0.sizeBytes) },
            Column(title: "xxh64", width: 90) { shortHash($0.hashes["xxh64"]) },
        ]
        // Remaining width for per-destination check columns, capped so the
        // table never overflows the page — simplest-option choice: a job
        // with more destinations than fit just shows the first N, noted in
        // the last shown column's title.
        let used = columns.reduce(0) { $0 + $1.width }
        let available = pageWidth - margin * 2 - used
        let destColumnWidth: CGFloat = 42
        let maxDestColumns = max(0, Int(available / destColumnWidth))
        let shownDestinations = Array(data.destinations.prefix(maxDestColumns))
        for (index, dest) in shownDestinations.enumerated() {
            var title = "Dest \(index + 1)"
            if index == shownDestinations.count - 1, data.destinations.count > shownDestinations.count {
                title += " (+\(data.destinations.count - shownDestinations.count))"
            }
            columns.append(Column(title: title, width: destColumnWidth) { row in
                (row.perDestinationVerified?[dest.id] == true) ? "OK" : "X"
            })
        }
        return columns
    }

    private static func assetColumns() -> [Column] {
        [
            Column(title: "Path", width: 300) { truncateMiddle($0.relativePath, max: 48) },
            Column(title: "Size", width: 70) { byteString($0.sizeBytes) },
            Column(title: "xxh64", width: 90) { shortHash($0.hashes["xxh64"]) },
            Column(title: "Verified", width: 60) { "\($0.verifiedCopies)" },
        ]
    }

    private static func drawTableHeaderRow(_ pdf: CGContext, columns: [Column], y: CGFloat) {
        var x = margin
        for column in columns {
            drawText(column.title, font: tableHeaderFont, at: CGPoint(x: x, y: y), in: pdf)
            x += column.width
        }
    }

    private static func drawTableRow(_ pdf: CGContext, columns: [Column], row: ReportFileRow, y: CGFloat) {
        var x = margin
        for column in columns {
            drawText(column.value(row), font: tableBodyFont, at: CGPoint(x: x, y: y), in: pdf)
            x += column.width
        }
    }

    // MARK: - Contact sheet

    private static func drawContactSheetPages(
        _ pdf: CGContext,
        cells: [ContactSheetCell],
        truncated: Bool,
        thumbnailsURL: URL?,
        pageNumber: inout Int
    ) {
        guard !cells.isEmpty else { return }

        let gridTop = pageHeight - margin - 30
        let gridBottom = margin + 24
        let gridWidth = pageWidth - margin * 2
        let gridHeight = gridTop - gridBottom
        let cellWidth = gridWidth / CGFloat(contactCols)
        let cellHeight = gridHeight / CGFloat(contactRows)
        let cellsPerPage = contactCols * contactRows

        var index = 0
        while index < cells.count {
            pageNumber += 1
            pdf.beginPDFPage(nil)
            drawText("Contact Sheet", font: headingFont, at: CGPoint(x: margin, y: pageHeight - margin), in: pdf)

            let pageEnd = min(index + cellsPerPage, cells.count)
            for slot in index..<pageEnd {
                let cell = cells[slot]
                let posInPage = slot - index
                let col = posInPage % contactCols
                let row = posInPage / contactCols
                let cellTop = gridTop - CGFloat(row) * cellHeight
                let rect = CGRect(
                    x: margin + CGFloat(col) * cellWidth + 4,
                    y: cellTop - cellHeight + 4,
                    width: cellWidth - 8,
                    height: cellHeight - 8
                )
                drawContactCell(pdf, cell: cell, rect: rect, thumbnailsURL: thumbnailsURL)
            }
            index = pageEnd

            if truncated, index >= cells.count {
                drawText(
                    "Showing first \(cells.count) items — more exist and were not included.",
                    font: smallFont,
                    at: CGPoint(x: margin, y: margin + 8),
                    in: pdf
                )
            }
            drawFooter(pdf, pageNumber: pageNumber)
            pdf.endPDFPage()
        }
    }

    private static func drawContactCell(_ pdf: CGContext, cell: ContactSheetCell, rect: CGRect, thumbnailsURL: URL?) {
        let captionHeight: CGFloat = 12
        let imageRect = CGRect(x: rect.minX, y: rect.minY + captionHeight, width: rect.width, height: rect.height - captionHeight)

        var drewImage = false
        if let fileId = cell.thumbnailFileId, let thumbnailsURL {
            let imageURL = thumbnailsURL.appendingPathComponent("\(fileId).heic")
            if let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
               let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                pdf.saveGState()
                pdf.draw(cgImage, in: aspectFitRect(imageSize: CGSize(width: cgImage.width, height: cgImage.height), in: imageRect))
                pdf.restoreGState()
                drewImage = true
            }
        }
        if !drewImage {
            pdf.saveGState()
            pdf.setFillColor(CGColor(gray: 0.85, alpha: 1))
            pdf.fill(imageRect)
            pdf.restoreGState()
        }
        drawText(truncateMiddle(cell.caption, max: 30), font: captionFont, at: CGPoint(x: rect.minX, y: rect.minY), in: pdf)
    }

    private static func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        let x = bounds.midX - width / 2
        let y = bounds.midY - height / 2
        return CGRect(x: x, y: y, width: width, height: height)
    }

    // MARK: - Footer

    private static func drawFooter(_ pdf: CGContext, pageNumber: Int) {
        drawText("Page \(pageNumber)", font: smallFont, at: CGPoint(x: pageWidth - margin - 40, y: margin - 14), in: pdf)
    }

    // MARK: - Text drawing helpers

    private static func drawText(_ string: String, font: CTFont, at point: CGPoint, in context: CGContext) {
        let attributed = CFAttributedStringCreate(
            nil, string as CFString, [kCTFontAttributeName: font] as CFDictionary
        )
        guard let attributed else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        context.saveGState()
        context.textPosition = point
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// Draws `text` as a single line at `at`, truncating with an ellipsis if
    /// it would exceed `maxWidth` — the summary page's lines are already
    /// short/pre-composed, so this is a defensive cap rather than real
    /// paragraph wrapping.
    private static func drawWrappedLine(_ context: CGContext, _ text: String, font: CTFont, at point: CGPoint, maxWidth: CGFloat) {
        let attributed = CFAttributedStringCreate(nil, text as CFString, [kCTFontAttributeName: font] as CFDictionary)
        guard let attributed else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let lineToDraw: CTLine
        if width > maxWidth {
            let truncated = CFAttributedStringCreate(
                nil, (truncateMiddle(text, max: 100)) as CFString, [kCTFontAttributeName: font] as CFDictionary
            )!
            lineToDraw = CTLineCreateWithAttributedString(truncated)
        } else {
            lineToDraw = line
        }
        context.saveGState()
        context.textPosition = point
        CTLineDraw(lineToDraw, context)
        context.restoreGState()
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

// MARK: - Small shared formatting helpers (kept local to avoid depending on
// the `Offload` app target's `Formatting` type, which isn't importable here)

func truncateMiddle(_ path: String, max: Int) -> String {
    guard path.count > max else { return path }
    let keep = Swift.max((max - 1) / 2, 4)
    return "\(path.prefix(keep))…\(path.suffix(keep))"
}

func byteString(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func shortHash(_ hash: String?) -> String {
    guard let hash else { return "—" }
    return hash.count > 12 ? String(hash.prefix(12)) + "…" : hash
}
