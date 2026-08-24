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
///
/// V2-M1: List and Thumbnails modes additionally offer a "Group Clips"
/// toggle. Grouped: a windowed Clips table/grid (`ClipTableModel`, over
/// `LibraryQueries.clipsPage`) plus a windowed loose-files table/grid below
/// it (a second `FileTableModel` filtered `clipFilter: .isNull`) — two
/// stacked sections rather than one interleaved list, the simplest correct
/// presentation per the milestone spec. Selecting a clip drills into its
/// frames/parts (a third windowing filter, `.equals(clipId)`, reusing the
/// same `tableModel` ungrouped mode already uses, since the two are mutually
/// exclusive states) with a back control. Ungrouped mode is unchanged.
struct MiddlePaneView: View {
    @Environment(AppModel.self) private var model

    @State private var mode: MiddleMode = .metadata
    @State private var tableModel = FileTableModel()
    @State private var clipTableModel = ClipTableModel()
    @State private var looseFilesModel = FileTableModel()
    @State private var liveAggregate = LiveQuery<SelectionAggregate>()
    @State private var assetCountForFolder: Int?

    /// Default ON when the current selection has >=1 clip, OFF otherwise
    /// (re-derived on every new folder/asset selection) — manual override
    /// afterward is allowed; the checkbox below just flips this directly.
    @State private var groupClips = false
    @State private var drilledInClip: ClipRecord?
    @State private var currentAssetIds: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            Picker("View", selection: $mode) {
                ForEach(MiddleMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)

            if mode != .metadata {
                groupClipsRow
                Divider()
            }

            Divider()

            Group {
                switch mode {
                case .metadata:
                    MetadataView(aggregate: liveAggregate.value, assetCount: assetCountForFolder)
                case .list:
                    listModeContent
                case .thumbnails:
                    thumbnailsModeContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { refreshSelection() }
        .onChange(of: model.selectedFolderId) { refreshSelection() }
        .onChange(of: model.selectedAssetId) { refreshSelection() }
        .onDisappear { liveAggregate.stop() }
    }

    // MARK: Group-clips toggle row

    private var groupClipsRow: some View {
        HStack {
            Toggle("Group Clips", isOn: $groupClips)
                .toggleStyle(.checkbox)
                .onChange(of: groupClips) {
                    exitDrillIn()
                    reconfigureFileModels()
                }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    // MARK: List mode

    @ViewBuilder
    private var listModeContent: some View {
        if !groupClips {
            FileListTableView(model: tableModel)
        } else if let drilledInClip {
            VStack(spacing: 0) {
                drillInBar(clip: drilledInClip)
                Divider()
                FileListTableView(model: tableModel)
            }
        } else {
            VStack(spacing: 0) {
                sectionLabel("Clips")
                ClipListTableView(model: clipTableModel, onSelectClip: drillInto)
                    .frame(maxHeight: 260)
                Divider()
                sectionLabel("Loose Files")
                FileListTableView(model: looseFilesModel)
            }
        }
    }

    // MARK: Thumbnails mode

    @ViewBuilder
    private var thumbnailsModeContent: some View {
        if !groupClips {
            FileThumbnailGridView(model: tableModel, thumbnailsURL: model.bundle?.thumbnailsURL)
        } else if let drilledInClip {
            VStack(spacing: 0) {
                drillInBar(clip: drilledInClip)
                Divider()
                FileThumbnailGridView(model: tableModel, thumbnailsURL: model.bundle?.thumbnailsURL)
            }
        } else {
            VStack(spacing: 0) {
                sectionLabel("Clips")
                ScrollView {
                    ClipThumbnailGridView(
                        model: clipTableModel,
                        queries: model.queries,
                        thumbnailsURL: model.bundle?.thumbnailsURL,
                        onSelectClip: drillInto
                    )
                    .padding(12)
                }
                .frame(maxHeight: 260)
                Divider()
                sectionLabel("Loose Files")
                // `FileThumbnailGridView` owns its own `ScrollView` (same as
                // the ungrouped case above) — bounding the Clips section's
                // height above, rather than nesting a second `ScrollView`
                // around both sections, is the simplest way to give this one
                // the rest of the pane's height without ambiguous nested
                // scroll-view sizing.
                FileThumbnailGridView(model: looseFilesModel, thumbnailsURL: model.bundle?.thumbnailsURL)
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func drillInBar(clip: ClipRecord) -> some View {
        HStack(spacing: 8) {
            Button {
                exitDrillIn()
            } label: {
                Label("Clips", systemImage: "chevron.left")
            }
            .buttonStyle(.plain)
            Text(clip.name).font(.headline)
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    // MARK: Selection plumbing

    private func refreshSelection() {
        guard let queries = model.queries, let bundle = model.bundle else {
            assetCountForFolder = nil
            liveAggregate.stop()
            currentAssetIds = []
            drilledInClip = nil
            model.selectedClipId = nil
            tableModel.configure(queries: nil, assetIds: [])
            clipTableModel.configure(queries: nil, assetIds: [])
            looseFilesModel.configure(queries: nil, assetIds: [])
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
        currentAssetIds = assetIds

        liveAggregate.start(queries.observeAggregate(assetIds: assetIds), in: bundle.dbPool)
        groupClips = ((try? queries.aggregate(assetIds: assetIds).clipCount) ?? 0) > 0
        drilledInClip = nil

        model.selectedFileIds = []
        model.selectedFileRecords = []
        model.selectedClipId = nil

        reconfigureFileModels()
        clipTableModel.configure(queries: queries, assetIds: assetIds)
    }

    private func reconfigureFileModels() {
        guard let queries = model.queries else { return }
        if groupClips, let drilledInClip {
            tableModel.configure(queries: queries, assetIds: currentAssetIds, clipFilter: .equals(drilledInClip.id))
        } else {
            tableModel.configure(queries: queries, assetIds: currentAssetIds, clipFilter: .any)
        }
        looseFilesModel.configure(queries: queries, assetIds: currentAssetIds, clipFilter: .isNull)
    }

    private func drillInto(_ clip: ClipRecord) {
        drilledInClip = clip
        model.selectedClipId = clip.id
        model.selectedFileIds = []
        model.selectedFileRecords = []
        tableModel.configure(queries: model.queries, assetIds: currentAssetIds, clipFilter: .equals(clip.id))
    }

    private func exitDrillIn() {
        guard drilledInClip != nil else { return }
        drilledInClip = nil
        model.selectedClipId = nil
        tableModel.configure(queries: model.queries, assetIds: currentAssetIds, clipFilter: .any)
    }
}
