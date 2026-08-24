import AppKit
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
        Group {
            if model.selectedFileIds.count > 1 {
                MultiSelectionDetail(records: model.selectedFileRecords)
            } else if let fileId = model.selectedFileIds.first {
                SingleFileDetail(fileId: fileId)
            } else if let clipId = model.selectedClipId {
                ClipDetail(clipId: clipId)
            } else {
                Text("No selection")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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

                Divider()
                Text("Frames").font(.headline).padding(.horizontal).padding(.top, 8).padding(.bottom, 4)
                FileListTableView(model: framesModel)
            } else {
                Text("No selection")
                    .foregroundStyle(.secondary)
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
        VStack(alignment: .leading, spacing: 12) {
            Text("\(records.count) files selected").font(.headline)
            let totalBytes = records.reduce(Int64(0)) { $0 + $1.sizeBytes }
            LabeledContent("Total Size", value: ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SingleFileDetail: View {
    let fileId: String

    @Environment(AppModel.self) private var model
    @State private var detail: (file: FileRecord, instances: [FileInstanceRecord])?

    var body: some View {
        ScrollView {
            if let detail {
                VStack(alignment: .leading, spacing: 16) {
                    thumbnailOrIcon(for: detail.file)
                        .frame(width: 200, height: 140)
                        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.25)))

                    Form {
                        LabeledContent("Name", value: detail.file.fileName)
                        LabeledContent("Path", value: detail.file.relativePath)
                        LabeledContent(
                            "Size",
                            value: ByteCountFormatter.string(fromByteCount: detail.file.sizeBytes, countStyle: .file)
                        )
                        LabeledContent("Kind", value: detail.file.mediaKind.rawValue.capitalized)
                        if let codec = detail.file.codec {
                            LabeledContent("Codec", value: codec)
                        }
                        if let resolution = detail.file.resolution {
                            LabeledContent("Resolution", value: resolution)
                        }
                        if let duration = detail.file.durationSec {
                            LabeledContent("Duration", value: Formatting.duration(duration))
                        }
                        if let timecode = detail.file.timecode {
                            LabeledContent("Timecode", value: timecode)
                        }
                        if let hash = detail.file.xxh64 {
                            LabeledContent("xxh64") {
                                Text(hash)
                                    .font(.system(.body, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        if let hashedAt = detail.file.hashedAt {
                            LabeledContent("Hashed At", value: hashedAt.formatted(date: .abbreviated, time: .standard))
                        }
                    }

                    if !detail.instances.isEmpty {
                        Text("Verified Copies").font(.headline)
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(detail.instances, id: \.id) { instance in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(instance.rootPath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(Formatting.truncateMiddle(instance.absolutePath))
                                        .font(.system(.caption, design: .monospaced))
                                    if let verifiedAt = instance.verifiedAt {
                                        Text("Verified \(verifiedAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            } else {
                Text("No selection")
                    .foregroundStyle(.secondary)
                    .padding()
            }
        }
        .task(id: fileId) { load() }
    }

    private func load() {
        detail = (try? model.queries?.fileDetail(id: fileId)) ?? nil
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
                    .foregroundStyle(.secondary)
            }
        } else {
            Image(systemName: Formatting.symbolName(for: file.mediaKind))
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
        }
    }
}
