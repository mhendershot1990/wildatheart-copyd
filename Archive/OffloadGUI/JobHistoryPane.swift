import LibraryKit
import SwiftUI

/// Transfer tab, bottom-left: finished jobs via `observeJobHistory(limit:)`.
struct JobHistoryPane: View {
    @Environment(AppModel.self) private var model
    let viewModel: TransferViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(title: "History")

            let jobs = viewModel.history.value ?? []
            if jobs.isEmpty {
                Text("No finished jobs yet")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                List(jobs, id: \.id, selection: selectionBinding) { job in
                    HistoryJobRow(job: job, viewModel: viewModel)
                        .tag(job.id)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .panelBackground()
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
        VStack(alignment: .leading, spacing: Theme.s2) {
            HStack {
                Text(job.label).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                Spacer()
                JobStateBadge(state: job.state)
            }
            if let finishedAt = job.finishedAt {
                Text("Finished \(finishedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let errorSummary = job.errorSummary {
                Text(errorSummary)
                    .font(Theme.meta)
                    .foregroundStyle(Theme.statusFailed)
                    .lineLimit(2)
            }
            HStack {
                Spacer()
                Button {
                    rerun()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.textSecondary)
                .controlSize(.small)
                .help("Re-run")
                .disabled(viewModel.busyJobIds.contains(job.id) || model.engine == nil || model.queries == nil)
            }
        }
        .padding(Theme.s3)
        .elevatedCard()
        .padding(.vertical, Theme.s1)
    }

    private func rerun() {
        guard let engine = model.engine, let queries = model.queries else { return }
        viewModel.rerun(job, engine: engine, queries: queries, model: model)
    }
}
