#if DEBUG
import Foundation
import GRDB
import LibraryKit

/// DEBUG-only manual-smoke-test fixture: 2 folders, 3 assets spread across
/// them, ~500 file rows with varied names/sizes/media kinds/hashes, and a
/// scattering of verified `fileInstance` rows. Inserted directly via
/// `LibraryKit` records rather than `LibraryQueries` for the bits queries
/// doesn't cover (asset/file/instance creation) — acceptable as app-side
/// test scaffolding, per the milestone spec.
extension AppModel {
    func seedDemoData() {
        guard let bundle, let queries else { return }
        do {
            let day1 = try queries.createFolder(name: "Day 01", parentId: LibraryBundle.rootFolderID)
            let day2 = try queries.createFolder(name: "Day 02", parentId: LibraryBundle.rootFolderID)

            let assetSpecs: [(folderId: String, name: String)] = [
                (day1.id, "A001_Card"),
                (day1.id, "A002_Card"),
                (day2.id, "B001_Card"),
            ]

            let mediaKinds: [MediaKind] = [.video, .image, .audio, .sidecar, .other]
            let extsByKind: [MediaKind: [String]] = [
                .video: ["mov", "mp4", "r3d"],
                .image: ["jpg", "dng", "cr3"],
                .audio: ["wav", "mp3"],
                .sidecar: ["xml", "ale"],
                .other: ["txt"],
            ]

            let totalFiles = 500
            try bundle.dbPool.write { db in
                for (assetIndex, spec) in assetSpecs.enumerated() {
                    let asset = AssetRecord(
                        id: UUID().uuidString,
                        folderId: spec.folderId,
                        name: spec.name,
                        kind: .cameraCard,
                        originVolumeName: "DEMO_CARD_\(assetIndex)",
                        originPath: "/Volumes/DEMO_CARD_\(assetIndex)",
                        registeredAt: Date(),
                        registrationMode: .offload
                    )
                    try asset.insert(db)

                    let share = totalFiles / assetSpecs.count
                    let extra = assetIndex == assetSpecs.count - 1 ? totalFiles % assetSpecs.count : 0
                    let fileCount = share + extra

                    for i in 0..<fileCount {
                        let kind = mediaKinds[i % mediaKinds.count]
                        let ext = extsByKind[kind]?[i % (extsByKind[kind]?.count ?? 1)] ?? "bin"
                        let name = "\(spec.name)_\(String(format: "%04d", i)).\(ext)"
                        let hasHash = i.isMultiple(of: 3)
                        let hash = hasHash ? String(format: "%016x", UInt64(i) &* 0x9E3779B97F4A7C15) : nil

                        let file = FileRecord(
                            id: UUID().uuidString,
                            assetId: asset.id,
                            relativePath: name,
                            fileName: name,
                            ext: ext,
                            sizeBytes: Int64(10_000 + (i * 3_764_017) % 4_000_000_000),
                            modDate: Date().addingTimeInterval(-Double(i) * 60),
                            mediaKind: kind,
                            xxh64: hash,
                            hashedAt: hasHash ? Date() : nil
                        )
                        try file.insert(db)

                        if i.isMultiple(of: 10) {
                            let instance = FileInstanceRecord(
                                id: UUID().uuidString,
                                fileId: file.id,
                                rootPath: "/Volumes/DEMO_DEST",
                                absolutePath: "/Volumes/DEMO_DEST/\(spec.name)/\(name)",
                                xxh64: hash ?? "0000000000000000",
                                verifiedAt: Date(),
                                status: .verified
                            )
                            try instance.insert(db)
                        }
                    }
                }
            }
        } catch {
            presentError(error)
        }
    }
}
#endif
