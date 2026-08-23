import AppKit
import LibraryKit
import SwiftUI

/// Right pane: detail for the middle pane's current file selection.
/// - Nothing selected -> subdued placeholder.
/// - One file -> full detail via `LibraryQueries.fileDetail(id:)`.
/// - Multiple files -> a mini aggregate (count + total size), computed from
///   the already-loaded records the middle pane handed over (no extra query).
struct FileDetailPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.selectedFileIds.count > 1 {
                MultiSelectionDetail(records: model.selectedFileRecords)
            } else if let fileId = model.selectedFileIds.first {
                SingleFileDetail(fileId: fileId)
            } else {
                Text("No selection")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
