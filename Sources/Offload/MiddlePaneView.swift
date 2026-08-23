import LibraryKit
import SwiftUI

/// The three view modes of the middle pane's segmented control.
enum MiddleMode: String, CaseIterable, Identifiable {
    case metadata = "Metadata"
    case list = "List"
    case thumbnails = "Thumbnails"

    var id: String { rawValue }
}

/// Middle pane: reacts to the left pane's folder/asset selection by
/// resolving it to a set of asset ids (a folder's = `assetIds(inFolderRecursive:)`,
/// an asset's = itself), then feeds that into whichever of the three modes
/// is showing.
struct MiddlePaneView: View {
    @Environment(AppModel.self) private var model

    @State private var mode: MiddleMode = .metadata
    @State private var tableModel = FileTableModel()
    @State private var liveAggregate = LiveQuery<SelectionAggregate>()
    @State private var assetCountForFolder: Int?

    var body: some View {
        VStack(spacing: 0) {
            Picker("View", selection: $mode) {
                ForEach(MiddleMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)

            Divider()

            Group {
                switch mode {
                case .metadata:
                    MetadataView(aggregate: liveAggregate.value, assetCount: assetCountForFolder)
                case .list:
                    FileListTableView(model: tableModel)
                case .thumbnails:
                    FileThumbnailGridView(model: tableModel, thumbnailsURL: model.bundle?.thumbnailsURL)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { refreshSelection() }
        .onChange(of: model.selectedFolderId) { refreshSelection() }
        .onChange(of: model.selectedAssetId) { refreshSelection() }
        .onDisappear { liveAggregate.stop() }
    }

    private func refreshSelection() {
        guard let queries = model.queries, let bundle = model.bundle else {
            assetCountForFolder = nil
            liveAggregate.stop()
            tableModel.configure(queries: nil, assetIds: [])
            return
        }

        let assetIds: [String]
        if let assetId = model.selectedAssetId {
            assetIds = [assetId]
            assetCountForFolder = nil
        } else if let folderId = model.selectedFolderId {
            let ids = (try? queries.assetIds(inFolderRecursive: folderId)) ?? []
            assetIds = ids
            assetCountForFolder = ids.count
        } else {
            assetIds = []
            assetCountForFolder = nil
        }

        liveAggregate.start(queries.observeAggregate(assetIds: assetIds), in: bundle.dbPool)
        tableModel.configure(queries: queries, assetIds: assetIds)
        model.selectedFileIds = []
        model.selectedFileRecords = []
    }
}
