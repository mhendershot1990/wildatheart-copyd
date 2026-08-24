import AppKit
import LibraryKit
import Observation
import SwiftUI

extension CopyTaskRecord: Identifiable {}
extension CopyDestinationRecord: Identifiable {}

/// The state-filter picker's options for the job-detail task table — `TaskState`
/// itself has no "all" case, so this wraps it with one.
private enum TaskStateFilter: String, CaseIterable, Identifiable {
    case all, pending, copying, verifying, done, failed

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var taskState: TaskState? {
        switch self {
        case .all: return nil
        case .pending: return .pending
        case .copying: return .copying
        case .verifying: return .verifying
        case .done: return .done
        case .failed: return .failed
        }
    }
}

/// Windowed data source for the job-detail task table — mirrors
/// `FileTableModel`'s pagination pattern, but over `tasksPage(jobId:state:...)`.
@MainActor
@Observable
final class JobTaskTableModel {
    private(set) var tasks: [CopyTaskRecord] = []
    private(set) var reachedEnd = false
    private var isLoadingMore = false
    private var stateFilter: TaskState?

    private var queries: LibraryQueries?
    private var jobId: String?
    private let pageSize = 200

    func configure(queries: LibraryQueries?, jobId: String?, state: TaskState?) {
        self.queries = queries
        self.jobId = jobId
        self.stateFilter = state
        reload()
    }

    func changeFilter(_ state: TaskState?) {
        stateFilter = state
        reload()
    }

    func reload() {
        tasks = []
        reachedEnd = false
        loadNextPage(reset: true)
    }

    func loadMoreIfNeeded(currentItem: CopyTaskRecord) {
        guard let index = tasks.firstIndex(where: { $0.id == currentItem.id }) else { return }
        guard index >= tasks.count - 20 else { return }
        loadNextPage(reset: false)
    }

    private func loadNextPage(reset: Bool) {
        guard !isLoadingMore, !reachedEnd, let queries, let jobId else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let anchor: String? = reset ? nil : tasks.last?.id
            let page = try queries.tasksPage(jobId: jobId, state: stateFilter, limit: pageSize, after: anchor)
            tasks.append(contentsOf: page)
            if page.count < pageSize { reachedEnd = true }
        } catch {
            reachedEnd = true
        }
    }
}

/// Transfer tab, right pane: full detail for whichever job is selected in
/// either the active-jobs or history list.
struct JobDetailPane: View {
    @Environment(AppModel.self) private var model
    let viewModel: TransferViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(title: "Job Detail")
            Group {
                if let jobId = viewModel.selectedJobId, let job = resolveJob(id: jobId) {
                    JobDetailContent(job: job)
                        .id(jobId) // fresh state (filter, loaded pages) per job selection
                } else {
                    Text("No job selected")
                        .font(Theme.meta)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .panelBackground()
    }

    private func resolveJob(id: String) -> CopyJobRecord? {
        (viewModel.activeJobs.value ?? []).first { $0.id == id }
            ?? (viewModel.history.value ?? []).first { $0.id == id }
    }
}

private struct JobDetailContent: View {
    let job: CopyJobRecord

    @Environment(AppModel.self) private var model
    @State private var taskTableModel = JobTaskTableModel()
    @State private var stateFilter: TaskStateFilter = .all
    @State private var destinations: [CopyDestinationRecord] = []
    @State private var errorTasks: [CopyTaskRecord] = []
    @State private var hashedCount = 0
    @State private var isExportingReport = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.s4) {
                header
                destinationSection
                hashSummarySection
                filterPicker
                taskTable
                if !errorTasks.isEmpty {
                    errorSection
                }
            }
            .padding(Theme.s4)
        }
        .task(id: job.id) { await refreshLoop() }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.s1) {
            HStack {
                Text(job.label).font(.title3.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                JobStateBadge(state: job.state)
                Spacer()
                if isExportingReport {
                    ProgressView().controlSize(.small).tint(Theme.accent)
                }
                // V2-M6: report/CSV export makes sense for any job that's
                // actually finished (completed or failed) — legacy MHL v1
                // export keeps its own stricter, unchanged restriction (only
                // a completed offload job ever wrote a verified copy
                // anywhere `hashes()` covers).
                Menu("Export…") {
                    Button("Report PDF…") { exportReportPDF(contactSheet: false) }
                    Button("Report PDF with Contact Sheet…") { exportReportPDF(contactSheet: true) }
                    Button("CSV…") { exportReportCSV() }
                    Divider()
                    Button("Export MHL v1…") { exportMHLv1() }
                        .disabled(job.mode != .offload || job.state != .completed)
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(job.state != .completed && job.state != .failed)
            }
            Text(job.sourcePath).font(Theme.meta).foregroundStyle(Theme.textSecondary)
            Text("\(Self.modeLabel(job.mode)) · \(job.filesDone)/\(job.filesTotal) files · " +
                 "\(ByteCountFormatter.string(fromByteCount: job.bytesDone, countStyle: .file)) of " +
                 ByteCountFormatter.string(fromByteCount: job.bytesTotal, countStyle: .file))
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    /// V2-M3: `.verify`/`.mhlVerify` jobs write nothing anywhere, same as
    /// `.index` — "Offload" is the only mode that actually has destinations.
    private static func modeLabel(_ mode: JobMode) -> String {
        switch mode {
        case .offload: return "Offload"
        case .index: return "Index in place"
        case .verify: return "Verify copies"
        case .mhlVerify: return "Verify against MHL"
        }
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            Text("Destinations").font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
            if destinations.isEmpty {
                Text(job.mode == .offload ? "—" : "None (\(Self.modeLabel(job.mode).lowercased()))")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                ForEach(destinations) { destination in
                    HStack {
                        Text(destination.rootPath)
                            .font(Theme.mono)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        DestinationStatusBadge(status: destination.status)
                        Spacer()
                        Button {
                            revealMHL(for: destination)
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Theme.textSecondary)
                        .controlSize(.small)
                        .help("Reveal MHL")
                        .disabled(!mhlFolderExists(for: destination))
                    }
                    .padding(Theme.s3)
                    .elevatedCard()
                }
            }
        }
    }

    private var hashSummarySection: some View {
        Text("Hashed: \(hashedCount) / \(job.filesTotal)")
            .font(Theme.meta)
            .foregroundStyle(Theme.textSecondary)
    }

    private var filterPicker: some View {
        Picker("State", selection: $stateFilter) {
            ForEach(TaskStateFilter.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .onChange(of: stateFilter) { taskTableModel.changeFilter(stateFilter.taskState) }
    }

    private var taskTable: some View {
        Table(taskTableModel.tasks) {
            TableColumn("Path") { (task: CopyTaskRecord) in
                Text(task.relativePath)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .onAppear { taskTableModel.loadMoreIfNeeded(currentItem: task) }
            }
            TableColumn("Size") { (task: CopyTaskRecord) in
                Text(ByteCountFormatter.string(fromByteCount: task.sizeBytes, countStyle: .file))
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }
            TableColumn("State") { (task: CopyTaskRecord) in
                Text(task.state.rawValue.capitalized)
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }
            TableColumn("Attempt") { (task: CopyTaskRecord) in
                Text("\(task.attempt)")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }
            TableColumn("Error") { (task: CopyTaskRecord) in
                if let errorMessage = task.errorMessage {
                    Text(errorMessage).font(Theme.meta).foregroundStyle(Theme.statusFailed).lineLimit(1)
                } else {
                    Text("—").font(Theme.meta).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
        }
        .frame(minHeight: 220)
    }

    private var errorSection: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            Text("Errors (\(errorTasks.count))").font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
            VStack(alignment: .leading, spacing: Theme.s1) {
                ForEach(errorTasks) { task in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(task.relativePath).font(Theme.mono).foregroundStyle(Theme.textPrimary)
                        Text(task.errorMessage ?? "")
                            .font(Theme.meta)
                            .foregroundStyle(Theme.statusFailed)
                    }
                }
            }
        }
    }

    // MARK: Loading

    /// Reloads destinations/hash-summary/error-list/task-table every couple of
    /// seconds while this job's detail is showing — simplest way to keep the
    /// pane current for a running job without a dedicated observation for
    /// every one of these (the milestone doesn't call for the task table
    /// itself to be live; a short poll is the simplest option that still
    /// tracks a job actually in progress).
    private func refreshLoop() async {
        taskTableModel.configure(queries: model.queries, jobId: job.id, state: stateFilter.taskState)
        while !Task.isCancelled {
            reloadAncillary()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { break }
            taskTableModel.reload()
        }
    }

    private func reloadAncillary() {
        guard let queries = model.queries else { return }
        destinations = (try? queries.destinations(jobId: job.id)) ?? []
        hashedCount = (try? queries.hashedTaskCount(jobId: job.id)) ?? 0
        errorTasks = (try? queries.tasksPage(jobId: job.id, state: .failed, limit: 100, after: nil)) ?? []
    }

    private func mhlFolderExists(for destination: CopyDestinationRecord) -> Bool {
        var isDirectory: ObjCBool = false
        let path = URL(fileURLWithPath: destination.rootPath).appendingPathComponent("ascmhl").path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func revealMHL(for destination: CopyDestinationRecord) {
        let url = URL(fileURLWithPath: destination.rootPath).appendingPathComponent("ascmhl")
        NSWorkspace.shared.open(url)
    }

    // MARK: V2-M6 export menu

    /// All three actions just forward to `ReportExportController` — the
    /// NSSavePanel + off-main dispatch + error-alert plumbing shared with
    /// `FolderTreeView`'s asset-scope "Export ▸" menu.
    private func exportReportPDF(contactSheet: Bool) {
        ReportExportController.exportJobReportPDF(
            job: job, contactSheet: contactSheet, model: model, isExporting: $isExportingReport
        )
    }

    private func exportReportCSV() {
        ReportExportController.exportJobReportCSV(job: job, model: model, isExporting: $isExportingReport)
    }

    /// Unchanged behavior from before this milestone — just relocated into
    /// the new "Export ▸" menu and its implementation moved into
    /// `ReportExportController` (shared plumbing, no UI-visible change).
    private func exportMHLv1() {
        ReportExportController.exportJobMHLv1(job: job, model: model)
    }
}
