import AppKit
import CopyEngineKit
import Foundation
import LibraryKit
import SwiftUI

/// V2-M6: shared NSSavePanel + off-main dispatch for `JobDetailPane`'s and
/// `FolderTreeView`'s "Export ▸" menus. The actual PDF/CSV/ALE builders live
/// in `LibraryKit` (testable there, per the milestone's architecture note —
/// this executable target can't be imported by `LibraryKitTests`); this file
/// is only the panel/dispatch/error-alert glue that's specific to the app.
@MainActor
enum ReportExportController {
    // MARK: Job scope

    static func exportJobReportPDF(job: CopyJobRecord, contactSheet: Bool, model: AppModel, isExporting: Binding<Bool>) {
        guard let bundle = model.bundle else { return }
        guard let url = choosePanel(defaultName: "\(job.label)_report.pdf", extension: "pdf", title: "Export Report PDF") else {
            return
        }
        let context = makeContext(bundle: bundle)
        let options = PDFReportRenderer.Options(includeContactSheet: contactSheet, thumbnailsURL: bundle.thumbnailsURL)
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        run(isExporting: isExporting, model: model) {
            try PDFReportRenderer.renderJobReport(jobId: job.id, dataSource: dataSource, context: context, options: options, to: url)
        }
    }

    static func exportJobReportCSV(job: CopyJobRecord, model: AppModel, isExporting: Binding<Bool>) {
        guard let bundle = model.bundle else { return }
        guard let url = choosePanel(defaultName: "\(job.label).csv", extension: "csv", title: "Export CSV") else { return }
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        run(isExporting: isExporting, model: model) {
            try CSVExporter.exportJobReport(jobId: job.id, dataSource: dataSource, to: url)
        }
    }

    /// Unchanged from before this milestone (just relocated into the new
    /// "Export ▸" menu): builds MHL v1 entries from every `done` task and
    /// writes them via `MHLLegacyWriter`.
    static func exportJobMHLv1(job: CopyJobRecord, model: AppModel) {
        guard let queries = model.queries else { return }

        let panel = NSSavePanel()
        panel.title = "Export MHL v1"
        panel.nameFieldStringValue = "\(job.label).mhl"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension.lowercased() != "mhl" {
            url = url.appendingPathExtension("mhl")
        }

        let tasks = loadAllDoneTasks(jobId: job.id, queries: queries)
        let now = Date()
        let entries = tasks.map { task -> MHLEntry in
            var hashes = ExtraHashesJSON.decode(task.extraHashes)
            if let sourceXXH64 = task.sourceXXH64 {
                hashes[.xxh64] = sourceXXH64
            }
            return MHLEntry(relativePath: task.relativePath, sizeBytes: task.sizeBytes, hashes: hashes, hashDate: now)
        }
        let operatorName = AppSettings.shared.operatorName
        let creator = MHLCreatorInfo(
            toolName: AppInfo.appName,
            toolVersion: MHLWriter.toolVersion,
            hostname: ProcessInfo.processInfo.hostName,
            creationDate: now,
            operatorName: operatorName.isEmpty ? nil : operatorName
        )

        do {
            try MHLLegacyWriter.write(to: url, entries: entries, creator: creator)
        } catch {
            model.presentError(error)
        }
    }

    /// Pages through every `done` task for `jobId` — same discipline as
    /// every other bulk export in this app: never rely on whatever a
    /// windowed table model happens to have loaded on screen.
    private static func loadAllDoneTasks(jobId: String, queries: LibraryQueries) -> [CopyTaskRecord] {
        var result: [CopyTaskRecord] = []
        var anchor: String?
        let pageSize = 500
        while true {
            guard let page = try? queries.tasksPage(jobId: jobId, state: .done, limit: pageSize, after: anchor) else {
                break
            }
            result.append(contentsOf: page)
            guard page.count == pageSize, let lastId = page.last?.id else { break }
            anchor = lastId
        }
        return result
    }

    // MARK: Asset scope

    static func exportAssetReportPDF(asset: AssetRecord, contactSheet: Bool, model: AppModel, isExporting: Binding<Bool>) {
        guard let bundle = model.bundle else { return }
        guard let url = choosePanel(defaultName: "\(asset.name)_report.pdf", extension: "pdf", title: "Export Report PDF") else {
            return
        }
        let context = makeContext(bundle: bundle)
        let options = PDFReportRenderer.Options(includeContactSheet: contactSheet, thumbnailsURL: bundle.thumbnailsURL)
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        run(isExporting: isExporting, model: model) {
            try PDFReportRenderer.renderAssetReport(assetId: asset.id, dataSource: dataSource, context: context, options: options, to: url)
        }
    }

    static func exportAssetReportCSV(asset: AssetRecord, model: AppModel, isExporting: Binding<Bool>) {
        guard let bundle = model.bundle else { return }
        guard let url = choosePanel(defaultName: "\(asset.name).csv", extension: "csv", title: "Export CSV") else { return }
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        run(isExporting: isExporting, model: model) {
            try CSVExporter.exportAssetReport(assetId: asset.id, dataSource: dataSource, to: url)
        }
    }

    static func exportAssetALE(asset: AssetRecord, model: AppModel, isExporting: Binding<Bool>) {
        guard let bundle = model.bundle else { return }
        guard let url = choosePanel(defaultName: "\(asset.name).ale", extension: "ale", title: "Export ALE") else { return }
        let dataSource = ReportDataSource(dbPool: bundle.dbPool)
        run(isExporting: isExporting, model: model) {
            try ALEExporter.export(assetId: asset.id, dataSource: dataSource, to: url)
        }
    }

    // MARK: Shared plumbing

    private static func makeContext(bundle: LibraryBundle) -> ReportContext {
        let operatorName = AppSettings.shared.operatorName
        return ReportContext(
            appName: AppInfo.appName,
            appVersion: MHLWriter.toolVersion,
            libraryName: bundle.name,
            operatorName: operatorName.isEmpty ? nil : operatorName
        )
    }

    private static func choosePanel(defaultName: String, extension ext: String, title: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = defaultName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, var url = panel.url else { return nil }
        if url.pathExtension.lowercased() != ext {
            url = url.appendingPathExtension(ext)
        }
        return url
    }

    /// Runs `work` off-main (`Task.detached`, per the milestone's "runs
    /// off-main" instruction), toggling `isExporting` around it and routing
    /// any thrown error to `model.presentError` — the same alert path every
    /// other action in this app already uses.
    private static func run(isExporting: Binding<Bool>, model: AppModel, _ work: @escaping @Sendable () throws -> Void) {
        isExporting.wrappedValue = true
        Task.detached {
            let result = Result { try work() }
            await MainActor.run {
                isExporting.wrappedValue = false
                if case let .failure(error) = result {
                    model.presentError(error)
                }
            }
        }
    }
}
