import AppKit
import CopyEngineKit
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
        Group {
            if let jobId = viewModel.selectedJobId, let job = resolveJob(id: jobId) {
                JobDetailContent(job: job)
                    .id(jobId) // fresh state (filter, loaded pages) per job selection
            } else {
                Text("No job selected")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                destinationSection
                hashSummarySection
                filterPicker
                taskTable
                if !errorTasks.isEmpty {
                    errorSection
                }
            }
            .padding()
        }
        .task(id: job.id) { await refreshLoop() }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(job.label).font(.title3.weight(.semibold))
                JobStateBadge(state: job.state)
                Spacer()
                // V2-M4: legacy MHL v1 export only makes sense for a
                // completed offload job — an `.index`/`.verify`/`.mhlVerify`
                // job never wrote a verified copy anywhere `hashes()`
                // covers, and an incomplete job has nothing to export yet.
                Button("Export MHL v1…") { exportMHLv1() }
                    .controlSize(.small)
                    .disabled(job.mode != .offload || job.state != .completed)
            }
            Text(job.sourcePath).font(.caption).foregroundStyle(.secondary)
            Text("\(Self.modeLabel(job.mode)) · \(job.filesDone)/\(job.filesTotal) files · " +
                 "\(ByteCountFormatter.string(fromByteCount: job.bytesDone, countStyle: .file)) of " +
                 ByteCountFormatter.string(fromByteCount: job.bytesTotal, countStyle: .file))
                .font(.caption)
                .foregroundStyle(.secondary)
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
        VStack(alignment: .leading, spacing: 6) {
            Text("Destinations").font(.headline)
            if destinations.isEmpty {
                Text(job.mode == .offload ? "—" : "None (\(Self.modeLabel(job.mode).lowercased()))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(destinations) { destination in
                    HStack {
                        Text(destination.rootPath)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                        DestinationStatusBadge(status: destination.status)
                        Spacer()
                        Button("Reveal MHL") { revealMHL(for: destination) }
                            .controlSize(.small)
                            .disabled(!mhlFolderExists(for: destination))
                    }
                }
            }
        }
    }

    private var hashSummarySection: some View {
        Text("Hashed: \(hashedCount) / \(job.filesTotal)")
            .font(.callout)
            .foregroundStyle(.secondary)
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
                    .onAppear { taskTableModel.loadMoreIfNeeded(currentItem: task) }
            }
            TableColumn("Size") { (task: CopyTaskRecord) in
                Text(ByteCountFormatter.string(fromByteCount: task.sizeBytes, countStyle: .file))
            }
            TableColumn("State") { (task: CopyTaskRecord) in
                Text(task.state.rawValue.capitalized)
            }
            TableColumn("Attempt") { (task: CopyTaskRecord) in
                Text("\(task.attempt)")
            }
            TableColumn("Error") { (task: CopyTaskRecord) in
                if let errorMessage = task.errorMessage {
                    Text(errorMessage).foregroundStyle(.red).lineLimit(1)
                } else {
                    Text("—").foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .frame(minHeight: 220)
    }

    private var errorSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Errors (\(errorTasks.count))").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(errorTasks) { task in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(task.relativePath).font(.caption.weight(.medium))
                        Text(task.errorMessage ?? "")
                            .font(.caption)
                            .foregroundStyle(.red)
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

    // MARK: MHL v1 export

    /// NSSavePanel → build entries from every `done` task (all pages, not
    /// just whatever `taskTableModel`'s current filter/page happens to have
    /// loaded) → `MHLLegacyWriter`. Any algorithm without a v1 slot
    /// (`xxh3`/`sha256`/`c4`) is simply dropped per entry by the writer
    /// itself; this just hands it every hash the job actually computed.
    private func exportMHLv1() {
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

        let tasks = Self.loadAllDoneTasks(jobId: job.id, queries: queries)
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

    /// Pages through every `done` task for `jobId` — `tasksPage` never loads
    /// everything in one call, so export walks every page rather than
    /// relying on whatever `JobTaskTableModel` happens to have loaded for
    /// the on-screen table.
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
}
