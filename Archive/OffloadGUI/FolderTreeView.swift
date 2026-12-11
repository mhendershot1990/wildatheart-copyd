import CopyEngineKit
import LibraryKit
import SwiftUI

/// A single node in the outline: either a folder (with children) or an
/// asset (always a leaf). `OutlineGroup` needs one homogeneous recursive
/// type, hence this small wrapper enum over `FolderNode`'s two child kinds.
private enum TreeItem: Identifiable {
    case folder(FolderNode)
    case asset(AssetRecord)

    var id: String {
        switch self {
        case let .folder(node): return "folder:\(node.folder.id)"
        case let .asset(asset): return "asset:\(asset.id)"
        }
    }

    var children: [TreeItem]? {
        switch self {
        case let .folder(node):
            let items = node.subfolders.map(TreeItem.folder) + node.assets.map(TreeItem.asset)
            return items.isEmpty ? nil : items
        case .asset:
            return nil
        }
    }
}

private struct FolderEntry: Identifiable {
    let id: String
    let displayName: String
}

/// Left pane: an outline of `folderTree()`, kept live via
/// `observeFolderTree()`. Selecting a row updates `AppModel`'s
/// folder/asset selection, which the middle pane reacts to.
///
/// Drag-and-drop deviation: uses `.draggable`/`.dropDestination` with the
/// asset's id as a plain `String` (already `Transferable`) — the simplest
/// option that works, no custom `Transferable` type needed.
struct FolderTreeView: View {
    @Environment(AppModel.self) private var model
    @State private var tree = LiveQuery<FolderNode>()

    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var newFolderParentId = LibraryBundle.rootFolderID

    @State private var showRenameFolder = false
    @State private var renameFolderId = ""
    @State private var renameFolderText = ""

    @State private var showRenameAsset = false
    @State private var renameAssetId = ""
    @State private var renameAssetText = ""

    @State private var showDeleteAssetConfirm = false
    @State private var deleteAssetId = ""
    @State private var deleteAssetFileCount = 0

    /// V2-M6: shared with the asset context menu's "Export ▸" submenu —
    /// there's only ever one export in flight from this view at a time, so a
    /// single flag (rather than one per asset row) is the simplest option.
    @State private var isExportingReport = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(title: "Library")
            Group {
                if let root = tree.value {
                    // V2-M10: native single selection (bound to `AppModel`'s
                    // existing folder/asset selection via `selectionBinding`
                    // below) replacing the previous `onTapGesture` +
                    // manual `.listRowBackground` tint — gets keyboard
                    // navigation and the platform's own row highlight for
                    // free, tinted `Theme.accent` via `.tint` below.
                    List(selection: selectionBinding) {
                        OutlineGroup([TreeItem.folder(root)], children: \.children) { item in
                            row(for: item)
                                .tag(item.id)
                        }
                    }
                    .listStyle(.sidebar)
                    .tint(Theme.accent)
                    .overlay(alignment: .bottom) {
                        if isExportingReport {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Exporting…").font(.caption)
                            }
                            .padding(6)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .padding(.bottom, 6)
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .panelBackground()
        .onAppear(perform: startObserving)
        .onDisappear { tree.stop() }
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create", action: createFolder)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Folder", isPresented: $showRenameFolder) {
            TextField("Name", text: $renameFolderText)
            Button("Rename", action: renameFolder)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Asset", isPresented: $showRenameAsset) {
            TextField("Name", text: $renameAssetText)
            Button("Rename", action: renameAsset)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete Asset?", isPresented: $showDeleteAssetConfirm) {
            Button("Delete", role: .destructive, action: confirmDeleteAsset)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Deletes \(deleteAssetFileCount) file\(deleteAssetFileCount == 1 ? "" : "s") " +
                "from the library index — copied media on disk is not touched."
            )
        }
    }

    private func startObserving() {
        guard let bundle = model.bundle, let queries = model.queries else { return }
        tree.start(queries.observeFolderTree(), in: bundle.dbPool) { error in
            model.presentError(error)
        }
    }

    @ViewBuilder
    private func row(for item: TreeItem) -> some View {
        switch item {
        case let .folder(node):
            Label(node.folder.name, systemImage: "folder")
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .dropDestination(for: String.self) { items, _ in
                    guard let draggedAssetId = items.first else { return false }
                    moveAsset(draggedAssetId, toFolder: node.folder.id)
                    return true
                }
                .contextMenu {
                    Button("New Folder") { beginNewFolder(parentId: node.folder.id) }
                    if node.folder.id != LibraryBundle.rootFolderID {
                        Button("Rename") { beginRenameFolder(node.folder) }
                        Button("Delete") { deleteFolder(node.folder.id) }
                    }
                }

        case let .asset(asset):
            // V2-M2: icon by `AssetKind` — a `.cameraCard` asset (now that
            // `CardDetector` actually produces some) gets the card glyph;
            // a plain `.folder` asset gets a folder glyph instead of always
            // showing "sdcard" regardless of kind.
            Label(asset.name, systemImage: asset.kind == .cameraCard ? "sdcard" : "folder")
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .draggable(asset.id)
                .contextMenu {
                    Button("Rename") { beginRenameAsset(asset) }
                    Button("Delete") { beginDeleteAsset(asset.id) }
                    Menu("Move To") {
                        ForEach(flattenedFolders()) { entry in
                            Button(entry.displayName) { moveAsset(asset.id, toFolder: entry.id) }
                        }
                    }
                    Divider()
                    Button("Verify Copies…") { verifyCopies(asset) }
                    Divider()
                    Menu("Export…") {
                        Button("Report PDF…") {
                            ReportExportController.exportAssetReportPDF(
                                asset: asset, contactSheet: false, model: model, isExporting: $isExportingReport
                            )
                        }
                        Button("Report PDF with Contact Sheet…") {
                            ReportExportController.exportAssetReportPDF(
                                asset: asset, contactSheet: true, model: model, isExporting: $isExportingReport
                            )
                        }
                        Button("CSV…") {
                            ReportExportController.exportAssetReportCSV(asset: asset, model: model, isExporting: $isExportingReport)
                        }
                        Button("ALE…") {
                            ReportExportController.exportAssetALE(asset: asset, model: model, isExporting: $isExportingReport)
                        }
                    }
                }
        }
    }

    // MARK: Selection

    /// Bridges the `List`'s single-selection value (a `TreeItem.id`, i.e.
    /// `"folder:<id>"`/`"asset:<id>"`) to `AppModel`'s existing dual
    /// folder/asset selection fields — no new selection state, just a codec
    /// over the two that already exist.
    private var selectionBinding: Binding<String?> {
        Binding(
            get: {
                if let assetId = model.selectedAssetId { return "asset:\(assetId)" }
                if let folderId = model.selectedFolderId { return "folder:\(folderId)" }
                return nil
            },
            set: { newValue in
                guard let newValue else { return }
                if newValue.hasPrefix("asset:") {
                    select(assetId: String(newValue.dropFirst("asset:".count)))
                } else if newValue.hasPrefix("folder:") {
                    select(folderId: String(newValue.dropFirst("folder:".count)))
                }
            }
        )
    }

    private func select(folderId: String) {
        model.selectedFolderId = folderId
        model.selectedAssetId = nil
    }

    private func select(assetId: String) {
        model.selectedAssetId = assetId
        model.selectedFolderId = nil
    }

    // MARK: Folder list for "Move To"

    private func flattenedFolders() -> [FolderEntry] {
        guard let root = tree.value else { return [] }
        return flatten(root, depth: 0)
    }

    private func flatten(_ node: FolderNode, depth: Int) -> [FolderEntry] {
        var result = [FolderEntry(id: node.folder.id, displayName: String(repeating: "  ", count: depth) + node.folder.name)]
        for sub in node.subfolders {
            result.append(contentsOf: flatten(sub, depth: depth + 1))
        }
        return result
    }

    // MARK: Actions

    private func moveAsset(_ assetId: String, toFolder folderId: String) {
        do {
            try model.queries?.moveAsset(id: assetId, toFolder: folderId)
        } catch {
            model.presentError(error)
        }
    }

    private func beginNewFolder(parentId: String) {
        newFolderParentId = parentId
        newFolderName = ""
        showNewFolder = true
    }

    private func createFolder() {
        guard !newFolderName.isEmpty else { return }
        do {
            _ = try model.queries?.createFolder(name: newFolderName, parentId: newFolderParentId)
        } catch {
            model.presentError(error)
        }
    }

    private func beginRenameFolder(_ folder: FolderRecord) {
        renameFolderId = folder.id
        renameFolderText = folder.name
        showRenameFolder = true
    }

    private func renameFolder() {
        guard !renameFolderText.isEmpty else { return }
        do {
            try model.queries?.renameFolder(id: renameFolderId, to: renameFolderText)
        } catch {
            model.presentError(error)
        }
    }

    private func deleteFolder(_ id: String) {
        do {
            try model.queries?.deleteFolder(id: id)
            if model.selectedFolderId == id {
                model.selectedFolderId = LibraryBundle.rootFolderID
            }
        } catch {
            model.presentError(error)
        }
    }

    private func beginRenameAsset(_ asset: AssetRecord) {
        renameAssetId = asset.id
        renameAssetText = asset.name
        showRenameAsset = true
    }

    private func renameAsset() {
        guard !renameAssetText.isEmpty else { return }
        do {
            try model.queries?.renameAsset(id: renameAssetId, to: renameAssetText)
        } catch {
            model.presentError(error)
        }
    }

    /// V2-M3: "Verify Copies…" — re-reads and re-hashes every existing copy
    /// of `asset`'s files against the hashes recorded when they were
    /// originally offloaded, without touching any media. Creates and starts
    /// a `.verify` job (default `xxh64`-only, per the milestone's "defaults
    /// hardcoded for now" note — a per-job algorithm picker for verify jobs
    /// isn't specified, so this keeps it to the one algorithm every asset is
    /// guaranteed to have a baseline for), then switches to the Transfer tab
    /// so its progress is immediately visible.
    private func verifyCopies(_ asset: AssetRecord) {
        guard let engine = model.engine else { return }
        Task {
            do {
                let jobId = try await engine.createVerifyJob(
                    assetId: asset.id,
                    label: "Verify \(asset.name)"
                )
                try await engine.start(jobId: jobId)
                model.selectedTab = .transfer
            } catch {
                model.presentError(error)
            }
        }
    }

    private func beginDeleteAsset(_ id: String) {
        deleteAssetId = id
        deleteAssetFileCount = (try? model.queries?.fileCountAndBytes(assetIds: [id]).count) ?? 0
        showDeleteAssetConfirm = true
    }

    private func confirmDeleteAsset() {
        do {
            try model.queries?.deleteAsset(id: deleteAssetId)
            if model.selectedAssetId == deleteAssetId {
                model.selectedAssetId = nil
                model.selectedFolderId = LibraryBundle.rootFolderID
            }
        } catch {
            model.presentError(error)
        }
    }
}
