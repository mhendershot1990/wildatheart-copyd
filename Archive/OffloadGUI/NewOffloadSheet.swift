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
    /// computes, and how thoroughly it verifies. V2-M5: seeded from
    /// `AppSettings.defaultHashAlgos`/`defaultVerifyMode` on appear, rather
    /// than a hardcoded default — this sheet remains the only place to
    /// override them per-job.
    @State private var extraHashAlgos: Set<HashAlgorithm> = []
    @State private var verifyMode: VerifyMode = .standard
    /// V2-M5: seeded from `AppSettings.defaultMaxRetries`/`defaultPreserveAttributes`.
    @State private var maxRetries = 1
    @State private var preserveAttributes: AttributePreservation = .datesPerms

    /// V2-M5: the "Filters" `DisclosureGroup`'s fields — comma-separated glob
    /// lists, parsed into a `FileFilter` (or `nil`, if every field is at its
    /// v1-equivalent default) only at submit time.
    @State private var filtersExpanded = false
    @State private var includeText = ""
    @State private var excludeText = ""
    @State private var skipHidden = true

    /// V2-M7 §1: only ever shown (and so only ever meaningful) when `source`
    /// is itself a mounted volume's root — see `sourceIsVolumeRoot`.
    @State private var ejectSourceWhenDone = false

    /// V2-M7 §4: offload presets. `subfolderTemplate` is rendered (via
    /// `TemplateRenderer`) into a relative path appended to every chosen
    /// destination at submit time; `presets`/`selectedPresetId` back the
    /// picker at the top of the sheet.
    @State private var presets: [PresetRecord] = []
    @State private var selectedPresetId: String?
    @State private var subfolderTemplate = ""

    private let mountedVolumes = Self.loadMountedVolumes()
    private let settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("New Offload")
                .font(.title2.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, Theme.s3)

            ScrollView {
                Form {
                    presetSection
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
                    filtersSection

                    TextField("Label", text: $label)

                    Picker("Library folder", selection: $targetFolderId) {
                        ForEach(folderEntries) { entry in
                            Text(entry.displayName).tag(entry.id)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(mode == .offload ? "Start Offload" : "Start Indexing") { submit() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .disabled(!canSubmit || isSubmitting)
            }
            .padding(20)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 560, idealHeight: 680)
        .onAppear {
            loadFolderTree()
            seedDefaultsFromSettings()
            loadPresets()
            applyPrefilledSourceIfNeeded()
        }
        .onChange(of: source) {
            if let source { updateLabelIfDefault(newSource: source) }
        }
    }

    // MARK: V2-M7 §2 — card-insert offer prefill

    /// If the card-insert offer's "Offload…" action set a source before
    /// presenting this sheet, apply it once and clear it — see
    /// `AppModel.prefilledOffloadSource`'s doc.
    private func applyPrefilledSourceIfNeeded() {
        guard let prefilled = model.prefilledOffloadSource else { return }
        model.prefilledOffloadSource = nil
        selectedVolume = nil
        source = prefilled
    }

    /// V2-M5: pulls this sheet's per-job defaults from `AppSettings`, once,
    /// on appear — after this, the user is free to override any of them for
    /// just this job without touching the app-wide default.
    private func seedDefaultsFromSettings() {
        extraHashAlgos = settings.defaultHashAlgos
        verifyMode = settings.defaultVerifyMode
        maxRetries = settings.defaultMaxRetries
        preserveAttributes = settings.defaultPreserveAttributes
    }

    private var canSubmit: Bool {
        guard source != nil else { return false }
        if mode == .offload, destinations.isEmpty { return false }
        return !label.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: Section header styling

    /// V2-M10: `PaneHeader`-style typography (small, uppercase, letter-spaced,
    /// `textSecondary`) for a `Form`'s `Section` header — no rule needed here
    /// (unlike `PaneHeader` itself), since `Form` already draws its own
    /// section separation.
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(Theme.paneHeader)
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(Theme.textSecondary)
    }

    // MARK: V2-M7 §4 — offload presets

    private var presetSection: some View {
        Section {
            Picker("Preset", selection: $selectedPresetId) {
                Text("None").tag(Optional<String>.none)
                ForEach(presets, id: \.id) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }
            .onChange(of: selectedPresetId) { applySelectedPreset() }

            HStack {
                Spacer()
                Button("Save as Preset…") { presentSavePresetPrompt() }
            }
        }
    }

    private func loadPresets() {
        presets = (try? model.queries?.presets()) ?? []
    }

    /// Applies the selected preset's destinations/hash-algos/verify-mode/
    /// subfolder template, and renders its `labelTemplate` into `label` —
    /// every one of these remains freely editable afterward, exactly like
    /// every other field this sheet seeds from `AppSettings` on appear.
    private func applySelectedPreset() {
        guard let selectedPresetId, let preset = presets.first(where: { $0.id == selectedPresetId }) else { return }
        destinations = Self.decodeDestinations(preset.destinationsJSON)
        let presetAlgos = preset.hashAlgosCSV.split(separator: ",").compactMap { HashAlgorithm(rawValue: String($0)) }
        extraHashAlgos = Set(presetAlgos).subtracting([.xxh64])
        verifyMode = preset.verifyMode
        subfolderTemplate = preset.subfolderTemplate
        let renderedLabel = TemplateRenderer.render(preset.labelTemplate, values: templateValues)
        label = renderedLabel
        lastAutoLabel = renderedLabel
    }

    /// Captures the sheet's CURRENT state — the label field verbatim (so a
    /// literal `{reel} {date}`-style template a user typed directly into it
    /// is preserved for future re-rendering, while a plain label saves as a
    /// plain label — simplest option, since this sheet has no separate
    /// template-editing field beyond the label itself), the subfolder
    /// template field, chosen destinations, hash algorithms, and verify
    /// mode — as a new named preset.
    private func presentSavePresetPrompt() {
        let alert = NSAlert()
        alert.messageText = "Save Preset"
        alert.informativeText = "Enter a name for this preset."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = label
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        savePreset(named: name)
    }

    private func savePreset(named name: String) {
        guard let queries = model.queries else { return }
        let record = PresetRecord(
            id: UUID().uuidString,
            name: name,
            destinationsJSON: Self.encodeDestinations(destinations),
            labelTemplate: label,
            subfolderTemplate: subfolderTemplate,
            hashAlgosCSV: selectedHashAlgos.map(\.rawValue).joined(separator: ","),
            verifyMode: verifyMode,
            createdAt: Date()
        )
        do {
            try queries.savePreset(record)
            loadPresets()
            selectedPresetId = record.id
        } catch {
            model.presentError(error)
        }
    }

    private static func decodeDestinations(_ json: String) -> [URL] {
        guard let data = json.data(using: .utf8),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return paths.map { URL(fileURLWithPath: $0) }
    }

    private static func encodeDestinations(_ urls: [URL]) -> String {
        let paths = urls.map(\.path)
        guard let data = try? JSONEncoder().encode(paths), let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    // MARK: Source

    private var sourceSection: some View {
        Section {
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
                    .foregroundStyle(source == nil ? Theme.textSecondary : Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let cardDetection, cardDetection.isCameraCard {
                Text("\(Self.vendorBadge(cardDetection.vendor)) camera card · Reel \(cardDetection.reelName ?? "unknown")")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }

            // V2-M7 §1: only offered when `source` is itself a mounted
            // volume's root — a plain subfolder chosen via "Choose Folder…"
            // has nothing sensible to eject.
            if sourceIsVolumeRoot {
                Toggle("Eject source when done", isOn: $ejectSourceWhenDone)
            }
        } header: {
            sectionHeader("Source")
        }
    }

    /// Whether `source` is itself one of `mountedVolumes`' roots (as opposed
    /// to a folder living somewhere on/under one) — the same comparison
    /// `NewOffloadSheet`'s own volume picker already uses to enumerate
    /// `mountedVolumes` in the first place.
    private var sourceIsVolumeRoot: Bool {
        guard let source else { return false }
        let standardizedSource = source.standardizedFileURL.path
        return mountedVolumes.contains { $0.standardizedFileURL.path == standardizedSource }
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
        Section {
            ForEach(destinations, id: \.self) { destination in
                HStack {
                    Text(destination.path)
                        .font(Theme.mono)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        destinations.removeAll { $0 == destination }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.textSecondary)
                    .help("Remove")
                }
                .padding(Theme.s2)
                .elevatedCard()
            }
            Button("Add Destination…") { addDestination() }

            TextField("Subfolder template (optional, e.g. {reel}/{date})", text: $subfolderTemplate)
            if !renderedSubfolder.isEmpty {
                Text("→ …/\(renderedSubfolder)")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }
        } header: {
            sectionHeader("Destinations")
        }
    }

    // MARK: V2-M7 §4 — subfolder template rendering

    /// The values every `TemplateRenderer` call in this sheet renders
    /// against — the current label text, the detected reel (if any), and
    /// the chosen source's own name standing in for `{volume}`.
    private var templateValues: TemplateRenderer.Values {
        TemplateRenderer.Values(
            date: Date(),
            label: label.isEmpty ? nil : label,
            reel: cardDetection?.reelName,
            volume: source?.lastPathComponent
        )
    }

    private var renderedSubfolder: String {
        TemplateRenderer.render(subfolderTemplate, values: templateValues)
    }

    /// Every chosen destination with `renderedSubfolder` appended, if it
    /// rendered to anything — the relative path this milestone's
    /// `copyDestination.rootPath` becomes at job-creation time. `destinations`
    /// unchanged when there's no subfolder template (matching every job
    /// created before this milestone).
    private func renderedDestinationURLs() -> [URL] {
        let subfolder = renderedSubfolder
        guard !subfolder.isEmpty else { return destinations }
        return destinations.map { $0.appendingPathComponent(subfolder, isDirectory: true) }
    }

    // MARK: Hash algorithms / verify mode

    /// V2-M3: `xxh64` is always on and its checkbox is disabled — it's the
    /// primary hash every other part of the engine (fileInstance/copyTask
    /// records, MHL manifests) already depends on. The other algorithms are
    /// opt-in extras layered on top.
    private var hashOptionsSection: some View {
        Section {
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
        } header: {
            sectionHeader("Hashing")
        }
    }

    private static let optionalAlgorithms: [HashAlgorithm] = [.xxh3_64, .md5, .sha1, .sha256, .c4]

    // MARK: Filters

    /// V2-M5: collapsed by default (`filtersExpanded` starts `false`) — most
    /// jobs want every file, so the common case shows nothing extra.
    private var filtersSection: some View {
        DisclosureGroup("Filters", isExpanded: $filtersExpanded) {
            TextField("Include (comma-separated globs)", text: $includeText)
            TextField("Exclude (comma-separated globs)", text: $excludeText)
            Toggle("Skip hidden files", isOn: $skipHidden)
            Text("Globs match a file's path relative to the source, e.g. \"A001/*\" or \"*.tmp\".")
                .font(Theme.meta)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    /// Parses `includeText`/`excludeText` into glob lists (trimmed,
    /// comma-separated, empty entries dropped) and builds a `FileFilter` —
    /// but only if there's actually something non-default to say: empty
    /// include/exclude AND `skipHidden` still at its own default (`true`)
    /// means `nil`, so a job with the Filters section left untouched behaves
    /// exactly like v1 (`FileScanner.scan`'s `filter: nil` case), including
    /// its no-extra-dotfile-skip semantics.
    private var parsedFilter: FileFilter? {
        let include = Self.parseGlobList(includeText)
        let exclude = Self.parseGlobList(excludeText)
        guard !include.isEmpty || !exclude.isEmpty || !skipHidden else { return nil }
        return FileFilter(include: include, exclude: exclude, skipHidden: skipHidden)
    }

    private static func parseGlobList(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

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
                    destinations: mode == .offload ? renderedDestinationURLs() : [],
                    label: label,
                    targetFolderId: targetFolderId,
                    mode: mode,
                    hashAlgos: selectedHashAlgos,
                    verifyMode: verifyMode,
                    maxRetries: maxRetries,
                    preserveAttributes: preserveAttributes,
                    filter: parsedFilter,
                    ejectSourceWhenDone: ejectSourceWhenDone && sourceIsVolumeRoot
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
