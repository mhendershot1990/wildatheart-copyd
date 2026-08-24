import AppKit
import CopyEngineKit
import LibraryKit
import SwiftUI

/// A flattened, indented folder-tree entry for the "Library folder" picker.
private struct FolderPickerEntry: Identifiable, Hashable {
    let id: String
    let displayName: String
}

/// The "Offload…" sheet: pick a source, zero-or-more destinations (offload
/// mode) or none (index mode), a label, and a library folder, then create +
/// start the job. Single-form layout, per the milestone's "single form is
/// fine" note.
struct NewOffloadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var source: URL?
    @State private var selectedVolume: URL?
    @State private var destinations: [URL] = []
    @State private var label = ""
    @State private var lastAutoLabel = ""
    /// V2-M2: a shallow re-scan of `source` for camera-card markers, run
    /// whenever it changes — drives the badge line below and the default
    /// label's reel-name preference. `nil` when `source` isn't (yet, or
    /// isn't) a recognized card.
    @State private var cardDetection: CardDetection?
    @State private var targetFolderId = LibraryBundle.rootFolderID
    @State private var mode: JobMode = .offload
    @State private var folderEntries: [FolderPickerEntry] = []
    @State private var isSubmitting = false
    /// V2-M3: which extra algorithms (beyond the always-on `xxh64`) this job
    /// computes, and how thoroughly it verifies. Hardcoded UI defaults for
    /// now — a Settings window to change the app-wide default arrives in
    /// V2-M5; this sheet is the only place to opt into anything beyond
    /// `xxh64`/`.standard` until then.
    @State private var extraHashAlgos: Set<HashAlgorithm> = []
    @State private var verifyMode: VerifyMode = .standard

    private let mountedVolumes = Self.loadMountedVolumes()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Offload").font(.title2.weight(.semibold))

            Form {
                sourceSection
                Picker("Mode", selection: $mode) {
                    Text("Copy to destinations (offload)").tag(JobMode.offload)
                    Text("Index in place (no copy)").tag(JobMode.index)
                }
                .pickerStyle(.radioGroup)

                if mode == .offload {
                    destinationsSection
                }

                hashOptionsSection

                TextField("Label", text: $label)

                Picker("Library folder", selection: $targetFolderId) {
                    ForEach(folderEntries) { entry in
                        Text(entry.displayName).tag(entry.id)
                    }
                }
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(mode == .offload ? "Start Offload" : "Start Indexing") { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit || isSubmitting)
            }
        }
        .padding(20)
        .frame(width: 520, height: 520)
        .onAppear(perform: loadFolderTree)
        .onChange(of: source) {
            if let source { updateLabelIfDefault(newSource: source) }
        }
    }

    private var canSubmit: Bool {
        guard source != nil else { return false }
        if mode == .offload, destinations.isEmpty { return false }
        return !label.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: Source

    private var sourceSection: some View {
        Section("Source") {
            Picker("Volume", selection: $selectedVolume) {
                Text("Choose…").tag(Optional<URL>.none)
                ForEach(mountedVolumes, id: \.self) { volume in
                    Text(Self.volumeDisplayName(volume)).tag(Optional(volume))
                }
            }
            .onChange(of: selectedVolume) {
                if let selectedVolume { source = selectedVolume }
            }

            HStack {
                Button("Choose Folder…") { chooseSourceFolder() }
                Text(source?.path ?? "No source selected")
                    .foregroundStyle(source == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let cardDetection, cardDetection.isCameraCard {
                Text("\(Self.vendorBadge(cardDetection.vendor)) camera card · Reel \(cardDetection.reelName ?? "unknown")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Simplest option for the "vendor glyph/name" badge text: a short emoji
    /// glyph followed by the vendor's display name, rather than an SF Symbol
    /// image (no obvious per-vendor system symbol exists) or a dedicated
    /// asset catalog of camera-brand icons.
    private static func vendorBadge(_ vendor: CameraVendor?) -> String {
        switch vendor {
        case .red: return "🔴 RED"
        case .arri: return "🎬 ARRI"
        case .sony: return "📷 Sony"
        case .blackmagic: return "🎥 Blackmagic"
        case .dji: return "🚁 DJI"
        case nil: return "📼 Unknown"
        }
    }

    private func chooseSourceFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Source"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedVolume = nil
        source = url
    }

    // MARK: Destinations

    private var destinationsSection: some View {
        Section("Destinations") {
            ForEach(destinations, id: \.self) { destination in
                HStack {
                    Text(destination.path).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Remove") { destinations.removeAll { $0 == destination } }
                }
            }
            Button("Add Destination…") { addDestination() }
        }
    }

    // MARK: Hash algorithms / verify mode

    /// V2-M3: `xxh64` is always on and its checkbox is disabled — it's the
    /// primary hash every other part of the engine (fileInstance/copyTask
    /// records, MHL manifests) already depends on. The other algorithms are
    /// opt-in extras layered on top.
    private var hashOptionsSection: some View {
        Section("Hashing") {
            HStack(spacing: 16) {
                Toggle("xxh64", isOn: .constant(true)).disabled(true)
                ForEach(Self.optionalAlgorithms, id: \.self) { algo in
                    Toggle(algo.displayName, isOn: binding(for: algo))
                }
            }
            Picker("Verify", selection: $verifyMode) {
                Text("Standard").tag(VerifyMode.standard)
                Text("Paranoid (re-read source)").tag(VerifyMode.paranoid)
            }
            .pickerStyle(.radioGroup)
        }
    }

    private static let optionalAlgorithms: [HashAlgorithm] = [.xxh3_64, .md5, .sha1, .sha256, .c4]

    private func binding(for algo: HashAlgorithm) -> Binding<Bool> {
        Binding(
            get: { extraHashAlgos.contains(algo) },
            set: { isOn in
                if isOn { extraHashAlgos.insert(algo) } else { extraHashAlgos.remove(algo) }
            }
        )
    }

    private var selectedHashAlgos: [HashAlgorithm] {
        [.xxh64] + Self.optionalAlgorithms.filter { extraHashAlgos.contains($0) }
    }

    private func addDestination() {
        let panel = NSOpenPanel()
        panel.title = "Add Destination"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !destinations.contains(url) {
            destinations.append(url)
        }
    }

    // MARK: Label default

    private func updateLabelIfDefault(newSource: URL) {
        let detection = CardDetector.detect(root: newSource)
        cardDetection = detection

        let newDefault = Self.defaultLabel(for: newSource, cardDetection: detection)
        // Only overwrite the label when it still matches the *previous*
        // auto-generated default (or is empty) — i.e. only when the user
        // hasn't typed their own label in the meantime.
        if label.isEmpty || label == lastAutoLabel {
            label = newDefault
        }
        lastAutoLabel = newDefault
    }

    /// `"<reelName ?? sourceFolderName> <yyyy-MM-dd>"` per the milestone spec
    /// — a detected card's reel name takes priority over the source folder's
    /// own name when both are available.
    private static func defaultLabel(for source: URL, cardDetection: CardDetection?) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let base = cardDetection?.reelName ?? source.lastPathComponent
        return "\(base) \(formatter.string(from: Date()))"
    }

    // MARK: Library folder tree

    private func loadFolderTree() {
        guard let queries = model.queries, let root = try? queries.folderTree() else {
            folderEntries = [FolderPickerEntry(id: LibraryBundle.rootFolderID, displayName: "Library")]
            return
        }
        folderEntries = flatten(root, depth: 0)
        // Per spec: default root, regardless of whatever folder happens to be
        // selected in the Project Library tab.
        targetFolderId = LibraryBundle.rootFolderID
    }

    private func flatten(_ node: FolderNode, depth: Int) -> [FolderPickerEntry] {
        var result = [
            FolderPickerEntry(id: node.folder.id, displayName: String(repeating: "  ", count: depth) + node.folder.name),
        ]
        for sub in node.subfolders {
            result.append(contentsOf: flatten(sub, depth: depth + 1))
        }
        return result
    }

    // MARK: Mounted volumes

    private static func loadMountedVolumes() -> [URL] {
        FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey, .volumeIsRemovableKey],
            options: [.skipHiddenVolumes]
        ) ?? []
    }

    private static func volumeDisplayName(_ url: URL) -> String {
        (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? url.lastPathComponent
    }

    // MARK: Submit

    private func submit() {
        guard let engine = model.engine, let source else { return }
        isSubmitting = true
        Task {
            do {
                let jobId = try await engine.createJob(
                    source: source,
                    destinations: mode == .offload ? destinations : [],
                    label: label,
                    targetFolderId: targetFolderId,
                    mode: mode,
                    hashAlgos: selectedHashAlgos,
                    verifyMode: verifyMode
                )
                try await engine.start(jobId: jobId)
                model.kickThumbnails()
                model.selectedTab = .transfer
                dismiss()
            } catch {
                model.presentError(error)
            }
            isSubmitting = false
        }
    }
}
