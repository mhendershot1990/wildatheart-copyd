import LibraryKit
import SwiftUI

/// Transfer tab, bottom-left: finished jobs via `observeJobHistory(limit:)`.
struct JobHistoryPane: View {
    @Environment(AppModel.self) private var model
    let viewModel: TransferViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("History")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)

            let jobs = viewModel.history.value ?? []
            if jobs.isEmpty {
                Text("No finished jobs yet")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                List(jobs, id: \.id, selection: selectionBinding) { job in
                    HistoryJobRow(job: job, viewModel: viewModel)
                        .tag(job.id)
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var selectionBinding: Binding<String?> {
        Binding(get: { viewModel.selectedJobId }, set: { viewModel.selectedJobId = $0 })
    }
}

private struct HistoryJobRow: View {
    let job: CopyJobRecord
    let viewModel: TransferViewModel

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(job.label).font(.headline)
                Spacer()
                JobStateBadge(state: job.state)
            }
            if let finishedAt = job.finishedAt {
                Text("Finished \(finishedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let errorSummary = job.errorSummary {
                Text(errorSummary)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            HStack {
                Spacer()
                Button("Re-run") { rerun() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.busyJobIds.contains(job.id) || model.engine == nil || model.queries == nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func rerun() {
        guard let engine = model.engine, let queries = model.queries else { return }
        viewModel.rerun(job, engine: engine, queries: queries, model: model)
    }
}
