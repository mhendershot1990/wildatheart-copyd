import SwiftUI

/// The "Transfer view" tab: a left column (active jobs over history) and a
/// right detail pane for whichever job is selected in either list.
///
/// Deviation: `VSplitView` nested inside `HSplitView`, matching
/// `ProjectLibraryView`'s existing choice of plain SwiftUI split views over
/// an `NSSplitView`-backed representable — same reasoning, simplest option
/// that still gives native drag-resizing.
struct TransferView: View {
    @Environment(AppModel.self) private var model
    @State private var viewModel = TransferViewModel()

    var body: some View {
        HSplitView {
            VSplitView {
                ActiveJobsPane(viewModel: viewModel)
                    .frame(minHeight: 160, idealHeight: 320)
                JobHistoryPane(viewModel: viewModel)
                    .frame(minHeight: 120, idealHeight: 240)
            }
            .frame(minWidth: 320, idealWidth: 420)

            JobDetailPane(viewModel: viewModel)
                .frame(minWidth: 360)
        }
        .onAppear { viewModel.start(model: model) }
        .onDisappear { viewModel.stop() }
    }
}
