import Foundation
import LibraryKit
import SwiftUI

/// Middle pane, "Metadata" mode: renders a `SelectionAggregate` — file
/// count, total size, media-kind breakdown, hashed/verified counts — plus an
/// asset count when the current selection is a folder rather than a single
/// asset.
struct MetadataView: View {
    let aggregate: SelectionAggregate?
    let assetCount: Int?

    var body: some View {
        if let aggregate {
            Form {
                if let assetCount {
                    LabeledContent("Assets", value: "\(assetCount)")
                }
                LabeledContent("Files", value: "\(aggregate.fileCount)")
                LabeledContent("Clips", value: "\(aggregate.clipCount)")
                LabeledContent(
                    "Total Size",
                    value: ByteCountFormatter.string(fromByteCount: aggregate.totalBytes, countStyle: .file)
                )

                Section("By Media Kind") {
                    if aggregate.countsByMediaKind.isEmpty {
                        Text("—").foregroundStyle(Theme.textSecondary)
                    } else {
                        ForEach(
                            aggregate.countsByMediaKind.sorted { $0.key.rawValue < $1.key.rawValue },
                            id: \.key
                        ) { kind, count in
                            LabeledContent(kind.rawValue.capitalized) {
                                Text("\(count)").font(Theme.mono).foregroundStyle(Theme.textPrimary)
                            }
                        }
                    }
                }

                Section("Integrity") {
                    LabeledContent("Hashed") {
                        Text(
                            "\(aggregate.hashedCount) (\(Formatting.percent(aggregate.hashedCount, aggregate.fileCount)))"
                        )
                        .font(Theme.mono)
                        .foregroundStyle(Theme.textPrimary)
                    }
                    LabeledContent("Verified Copies") {
                        Text(
                            "\(aggregate.verifiedFileCount) (\(Formatting.percent(aggregate.verifiedFileCount, aggregate.fileCount)))"
                        )
                        .font(Theme.mono)
                        .foregroundStyle(Theme.textPrimary)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            Text("No selection")
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
