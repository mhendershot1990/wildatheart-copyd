import LibraryKit
import SwiftUI

/// Transfer tab, top-left: active/queued jobs via `observeActiveJobs()`.
struct ActiveJobsPane: View {
    @Environment(AppModel.self) private var model
    let viewModel: TransferViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(title: "Active")

            let jobs = viewModel.activeJobs.value ?? []
            if jobs.isEmpty {
                Text("No active or queued jobs")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                List(jobs, id: \.id, selection: selectionBinding) { job in
                    ActiveJobRow(job: job, viewModel: viewModel)
                        .tag(job.id)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                // `CopyJobRecord` isn't `Equatable`, so `.onChange(of: jobs)`
                // isn't available directly — a cheap string key covering every
                // field the rate estimator/rows care about stands in for it.
                .onChange(of: progressKey(jobs)) { viewModel.observeProgress(jobs) }
                .onAppear { viewModel.observeProgress(jobs) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .panelBackground()
    }

    private var selectionBinding: Binding<String?> {
        Binding(get: { viewModel.selectedJobId }, set: { viewModel.selectedJobId = $0 })
    }

    private func progressKey(_ jobs: [CopyJobRecord]) -> String {
        jobs.map { "\($0.id):\($0.bytesDone):\($0.filesDone):\($0.state.rawValue)" }.joined(separator: "|")
    }
}

private struct ActiveJobRow: View {
    let job: CopyJobRecord
    let viewModel: TransferViewModel

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            HStack {
                Text(job.label).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                Spacer()
                JobStateBadge(state: job.state)
            }

            Text(job.sourcePath)
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Text("→ \(destinationCount) destination\(destinationCount == 1 ? "" : "s")")
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)

            AccentProgressBar(value: Double(job.bytesDone) / Double(max(job.bytesTotal, 1)))

            HStack {
                Text("\(job.filesDone)/\(job.filesTotal) files")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
                if job.state == .running {
                    Text(viewModel.rateEstimator.rateString(jobId: job.id))
                        .font(Theme.meta)
                        .foregroundStyle(Theme.textSecondary)
                    Text("ETA \(viewModel.rateEstimator.etaString(jobId: job.id, bytesRemaining: job.bytesTotal - job.bytesDone))")
                        .font(Theme.meta)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                actionButtons
            }
        }
        .padding(Theme.s3)
        .elevatedCard()
        .padding(.vertical, Theme.s1)
    }

    private var destinationCount: Int {
        (try? model.queries?.destinations(jobId: job.id).count) ?? 0
    }

    private var isBusy: Bool { viewModel.busyJobIds.contains(job.id) }

    @ViewBuilder
    private var actionButtons: some View {
        if let engine = model.engine {
            HStack(spacing: Theme.s2) {
                if job.state == .running {
                    Button {
                        viewModel.pause(job.id, engine: engine)
                    } label: {
                        Image(systemName: "pause.fill")
                    }
                    .help("Pause")
                    .disabled(isBusy)
                }
                if job.state == .paused || job.state == .suspended {
                    Button {
                        viewModel.resume(job.id, engine: engine, model: model)
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .help("Resume")
                    .disabled(isBusy)
                }
                if job.state != .completed, job.state != .failed, job.state != .cancelled {
                    Button {
                        viewModel.cancel(job.id, engine: engine)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .help("Cancel")
                    .disabled(isBusy)
                }
                // V2-M7 §5: queue priority — only meaningful for a job still
                // sitting in the scheduled queue (never a running one, which
                // `moveScheduledJob` leaves untouched regardless).
                if job.state == .scheduled {
                    Button {
                        Task { await engine.moveScheduledJob(jobId: job.id, direction: .up) }
                    } label: {
                        Image(systemName: "arrow.up")
                    }
                    .help("Move up in queue")
                    Button {
                        Task { await engine.moveScheduledJob(jobId: job.id, direction: .down) }
                    } label: {
                        Image(systemName: "arrow.down")
                    }
                    .help("Move down in queue")
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Theme.textSecondary)
            .controlSize(.small)
        }
    }
}
