import AppKit
import AVFoundation
import AVKit
import CopyEngineKit
import LibraryKit
import SwiftUI

/// Right pane: detail for the middle pane's current file selection.
/// - Nothing selected -> subdued placeholder.
/// - One file -> full detail via `LibraryQueries.fileDetail(id:)`.
/// - Multiple files -> a mini aggregate (count + total size), computed from
///   the already-loaded records the middle pane handed over (no extra query).
/// - V2-M1: a clip selected (and no file selection) -> clip detail via
///   `LibraryQueries.clipDetail(id:)` plus a windowed frame list. File
///   selection still takes priority — selecting one of that clip's own
///   frames in the frame list below simply shows that frame's detail
///   instead, same as picking any other file.
struct FileDetailPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(title: "File Detail")
            Group {
                if model.selectedFileIds.count > 1 {
                    MultiSelectionDetail(records: model.selectedFileRecords)
                } else if let fileId = model.selectedFileIds.first {
                    SingleFileDetail(fileId: fileId)
                } else if let clipId = model.selectedClipId {
                    ClipDetail(clipId: clipId)
                } else {
                    Text("No selection")
                        .font(Theme.meta)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .panelBackground()
    }
}

private struct ClipDetail: View {
    let clipId: String

    @Environment(AppModel.self) private var model
    @State private var clip: ClipRecord?
    @State private var framesModel = FileTableModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let clip {
                Form {
                    LabeledContent("Name", value: clip.name)
                    LabeledContent("Type", value: Formatting.clipTypeBadge(clip.clipType))
                    LabeledContent("Frames", value: "\(clip.frameCount)")
                    LabeledContent("Range", value: Formatting.frameRange(clip))
                    LabeledContent(
                        "Total Size",
                        value: ByteCountFormatter.string(fromByteCount: clip.totalBytes, countStyle: .file)
                    )
                    LabeledContent("Directory", value: clip.directoryPath.isEmpty ? "/" : clip.directoryPath)
                }
                .formStyle(.grouped)
                .frame(maxHeight: 280)

                PaneHeader(title: "Frames")
                FileListTableView(model: framesModel)
            } else {
                Text("No selection")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
                    .padding()
            }
        }
        .task(id: clipId) { load() }
    }

    private func load() {
        let loaded = try? model.queries?.clipDetail(id: clipId)
        clip = loaded
        framesModel.configure(
            queries: model.queries,
            assetIds: loaded.map { [$0.assetId] } ?? [],
            clipFilter: .equals(clipId)
        )
    }
}

private struct MultiSelectionDetail: View {
    let records: [FileRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.s3) {
            Text("\(records.count) files selected").font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
            let totalBytes = records.reduce(Int64(0)) { $0 + $1.sizeBytes }
            LabeledContent("Total Size", value: ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
        }
        .padding(Theme.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SingleFileDetail: View {
    let fileId: String

    @Environment(AppModel.self) private var model
    @State private var detail: (file: FileRecord, instances: [FileInstanceRecord])?
    /// V2-M7 §6: non-nil only while a playable video's inline preview is
    /// active — replaces the static thumbnail above the metadata form.
    @State private var player: AVPlayer?
    /// Set once playability has actually been checked (async), so the
    /// "Preview not supported" caption only ever shows after that check
    /// completes — never while it's still pending.
    @State private var checkedPlayability = false

    var body: some View {
        ScrollView {
            if let detail {
                VStack(alignment: .leading, spacing: Theme.s4) {
                    previewArea(for: detail.file)
                    metadataGrid(for: detail.file)

                    if !detail.instances.isEmpty {
                        PaneHeader(title: "Verified Copies")
                        VStack(alignment: .leading, spacing: Theme.s2) {
                            ForEach(detail.instances, id: \.id) { instance in
                                instanceRow(instance)
                            }
                        }
                    }
                }
                .padding(Theme.s3)
            } else {
                Text("No selection")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
                    .padding()
            }
        }
        .task(id: fileId) { await load() }
        .onDisappear { teardownPlayer() }
    }

    /// Aligned label/value grid replacing the previous `Form`, per V2-M10's
    /// token pass — labels in `Theme.meta`/`textSecondary`, values in
    /// `Theme.rowTitle`/`textPrimary`, the hash row in `Theme.mono`.
    private func metadataGrid(for file: FileRecord) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: Theme.s3, verticalSpacing: Theme.s2) {
            metadataRow("Name", file.fileName)
            metadataRow("Path", file.relativePath)
            metadataRow("Size", ByteCountFormatter.string(fromByteCount: file.sizeBytes, countStyle: .file))
            metadataRow("Kind", file.mediaKind.rawValue.capitalized)
            if let codec = file.codec {
                metadataRow("Codec", codec)
            }
            if let resolution = file.resolution {
                metadataRow("Resolution", resolution)
            }
            if let duration = file.durationSec {
                metadataRow("Duration", Formatting.duration(duration))
            }
            if let timecode = file.timecode {
                metadataRow("Timecode", timecode)
            }
            if let hash = file.xxh64 {
                metadataHashRow("xxh64", hash)
            }
            if let hashedAt = file.hashedAt {
                metadataRow("Hashed At", hashedAt.formatted(date: .abbreviated, time: .standard))
            }
        }
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)
                .gridColumnAlignment(.trailing)
            Text(value)
                .font(Theme.rowTitle)
                .foregroundStyle(Theme.textPrimary)
                .gridColumnAlignment(.leading)
        }
    }

    private func metadataHashRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)
                .gridColumnAlignment(.trailing)
            Text(value)
                .font(Theme.mono)
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .gridColumnAlignment(.leading)
        }
    }

    private func instanceRow(_ instance: FileInstanceRecord) -> some View {
        VStack(alignment: .leading, spacing: Theme.s1) {
            Text(instance.rootPath)
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)
            Text(instance.absolutePath)
                .font(Theme.mono)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let verifiedAt = instance.verifiedAt {
                Text("Verified \(verifiedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(Theme.s3)
        .elevatedCard()
    }

    private func load() async {
        teardownPlayer()
        checkedPlayability = false

        let loaded = (try? model.queries?.fileDetail(id: fileId)) ?? nil
        detail = loaded
        guard let loaded, loaded.file.mediaKind == .video else {
            // Non-video selections (including image-sequence CLIP frames,
            // which never reach `SingleFileDetail` with a nil player set —
            // this pane only ever shows a thumbnail for them, unchanged from
            // before this milestone) never attempt a playability check.
            checkedPlayability = true
            return
        }

        guard let assetRecord = (try? model.queries?.asset(id: loaded.file.assetId)) ?? nil else {
            checkedPlayability = true
            return
        }
        guard let url = PlaybackURLResolver.resolve(
            instances: loaded.instances, originPath: assetRecord.originPath, relativePath: loaded.file.relativePath,
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        ) else {
            checkedPlayability = true
            return
        }

        let playbackAsset = AVURLAsset(url: url)
        let playable = (try? await playbackAsset.load(.isPlayable)) ?? false
        guard !Task.isCancelled else { return }
        checkedPlayability = true
        if playable {
            player = AVPlayer(url: url)
        }
    }

    private func teardownPlayer() {
        player?.pause()
        player = nil
    }

    /// V2-M10: fills the pane's width (minus the pane's own `Theme.s3`
    /// padding) at a fixed 16:9 aspect, replacing the previous fixed
    /// 280pt-wide frame — same treatment for the live player and the
    /// static thumbnail/icon fallback, so switching between them doesn't
    /// change the preview's footprint.
    @ViewBuilder
    private func previewArea(for file: FileRecord) -> some View {
        if let player {
            VideoPlayer(player: player)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: Theme.rMed).fill(Theme.bgElevated))
        } else {
            VStack(alignment: .leading, spacing: Theme.s2) {
                thumbnailOrIcon(for: file)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: Theme.rMed).fill(Theme.bgElevated))
                if file.mediaKind == .video, checkedPlayability {
                    Text("Preview not supported (RAW/unsupported codec)")
                        .font(Theme.meta)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private func thumbnailOrIcon(for file: FileRecord) -> some View {
        if let thumbnailsURL = model.bundle?.thumbnailsURL {
            let url = thumbnailsURL.appendingPathComponent("\(file.id).heic")
            if FileManager.default.fileExists(atPath: url.path), let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: Formatting.symbolName(for: file.mediaKind))
                    .font(.system(size: 48))
                    .foregroundStyle(Theme.textSecondary)
            }
        } else {
            Image(systemName: Formatting.symbolName(for: file.mediaKind))
                .font(.system(size: 48))
                .foregroundStyle(Theme.textSecondary)
        }
    }
}
