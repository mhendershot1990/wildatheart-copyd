import LibraryKit
import SwiftUI

/// Transfer tab, top-left: active/queued jobs via `observeActiveJobs()`.
struct ActiveJobsPane: View {
    @Environment(AppModel.self) private var model
    let viewModel: TransferViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Active")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)

            let jobs = viewModel.activeJobs.value ?? []
            if jobs.isEmpty {
                Text("No active or queued jobs")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                List(jobs, id: \.id, selection: selectionBinding) { job in
                    ActiveJobRow(job: job, viewModel: viewModel)
                        .tag(job.id)
                }
                .listStyle(.inset)
                // `CopyJobRecord` isn't `Equatable`, so `.onChange(of: jobs)`
                // isn't available directly — a cheap string key covering every
                // field the rate estimator/rows care about stands in for it.
                .onChange(of: progressKey(jobs)) { viewModel.observeProgress(jobs) }
                .onAppear { viewModel.observeProgress(jobs) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(job.label).font(.headline)
                Spacer()
                JobStateBadge(state: job.state)
            }

            Text(Formatting.truncateMiddle(job.sourcePath))
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("→ \(destinationCount) destination\(destinationCount == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)

            ProgressView(value: Double(job.bytesDone), total: Double(max(job.bytesTotal, 1)))
                .progressViewStyle(.linear)

            HStack {
                Text("\(job.filesDone)/\(job.filesTotal) files")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if job.state == .running {
                    Text(viewModel.rateEstimator.rateString(jobId: job.id))
                        .font(.caption)
                    Text("ETA \(viewModel.rateEstimator.etaString(jobId: job.id, bytesRemaining: job.bytesTotal - job.bytesDone))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                actionButtons
            }
        }
        .padding(.vertical, 4)
    }

    private var destinationCount: Int {
        (try? model.queries?.destinations(jobId: job.id).count) ?? 0
    }

    private var isBusy: Bool { viewModel.busyJobIds.contains(job.id) }

    @ViewBuilder
    private var actionButtons: some View {
        if let engine = model.engine {
            HStack(spacing: 6) {
                if job.state == .running {
                    Button("Pause") { viewModel.pause(job.id, engine: engine) }
                        .disabled(isBusy)
                }
                if job.state == .paused || job.state == .suspended {
                    Button("Resume") { viewModel.resume(job.id, engine: engine, model: model) }
                        .disabled(isBusy)
                }
                if job.state != .completed, job.state != .failed, job.state != .cancelled {
                    Button("Cancel") { viewModel.cancel(job.id, engine: engine) }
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
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}
