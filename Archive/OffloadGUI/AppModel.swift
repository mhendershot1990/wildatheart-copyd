import AppKit
import CopyEngineKit
import Foundation
import LibraryKit
import Observation
import ThumbnailKit

/// The app's single "which tab" switch. Content changes below the top pane;
/// the top pane itself never changes.
enum AppTab: String, CaseIterable, Identifiable {
    case library = "Project Library"
    case transfer = "Transfer View"

    var id: String { rawValue }
}

/// Wraps an error for presentation as a SwiftUI alert. Needs an `id` so it
/// can drive `.alert(item:)`-style presentation via a computed `Bool` binding.
struct PresentableError: Identifiable {
    let id = UUID()
    let message: String
}

/// Top-level app state: the open library (if any), recent libraries,
/// which tab is showing, and the current tree/file selection.
///
/// Chosen as `@Observable` (not `ObservableObject`) since it's the simpler,
/// newer option and the rest of the UI already leans on the Observation
/// framework for live query results.
@MainActor
@Observable
final class AppModel {
    // MARK: Library

    private(set) var bundle: LibraryBundle?
    private(set) var queries: LibraryQueries?

    /// The engine driving offload/index jobs for the currently open library.
    /// Created (with default config) when a library opens; dropped on close —
    /// `CopyEngine` has no explicit shutdown API, so releasing the only
    /// reference is the simplest correct teardown for v1 (any job it was
    /// mid-way through stays exactly where M4's crash-recovery design already
    /// expects an interrupted job to be found on next open).
    private(set) var engine: CopyEngine?

    /// Generates thumbnails (+ a few metadata fields) for `pending` files in the
    /// background. Created/started alongside `engine` when a library opens,
    /// stopped and dropped on close — same simplest-teardown reasoning as `engine`
    /// (`ThumbnailService` has no other explicit shutdown API beyond `stop()`,
    /// which this does call, unlike `engine`, since `stop()` is cheap and available).
    private(set) var thumbnailService: ThumbnailService?

    /// Watches for the source/destination volumes of running jobs disappearing
    /// (auto-suspend) or reappearing (resume prompt) while this library is open.
    /// Owned the same way as `engine`/`thumbnailService`.
    private(set) var volumeMonitor: VolumeMonitor?

    /// V2-M7: watches for jobs finishing (eject-when-done + completed/failed
    /// notifications) while this library is open. Owned the same way as
    /// `engine`/`thumbnailService`/`volumeMonitor`.
    private(set) var jobTransitionWatcher: JobTransitionWatcher?

    /// V2-M7: the one `JobNotifier` this process posts every notification
    /// through — decided once, up front, since whether a real
    /// `UNUserNotificationCenter` is safe to use never changes mid-process.
    private let notifier: JobNotifier = JobNotifierFactory.make()

    /// V2-M7 §2: set by the card-insert offer's "Offload…" action right
    /// before opening `showNewOffloadSheet`, so the sheet can pre-select
    /// this source instead of starting blank. `NewOffloadSheet` reads and
    /// immediately clears this on appear, so it never lingers for the next,
    /// ordinary "Offload…" open.
    var prefilledOffloadSource: URL?

    var libraryName: String { bundle?.name ?? "No Library" }

    // MARK: Crash-recovery prompt

    /// Ids returned by `recoverInterruptedJobs()` right after opening a
    /// library, if any — drives the "Jobs were interrupted. Resume now?" sheet.
    var interruptedJobIds: [String] = []

    // MARK: New offload sheet

    var showNewOffloadSheet = false

    // MARK: Recents

    private(set) var recentLibraries: [String] = []

    // MARK: Navigation / selection

    var selectedTab: AppTab = .library
    var selectedFolderId: String?
    var selectedAssetId: String?

    /// The file ids currently selected in the middle pane's List/Thumbnails
    /// view. Driving the right-hand detail pane.
    var selectedFileIds: Set<String> = []

    /// The full records for `selectedFileIds`, kept in step by the middle
    /// pane (which already has these rows loaded) so the right pane and any
    /// mini-aggregate never need a second fetch just to re-derive them.
    var selectedFileRecords: [FileRecord] = []

    /// V2-M1: the clip currently selected in the middle pane's grouped
    /// List/Thumbnails modes (set when a clip row/tile is clicked, which
    /// also drills into it) — drives the right pane's clip-detail view.
    /// `FileDetailPane` checks `selectedFileIds` first, so a file selected
    /// while drilled into this clip's frames still takes priority, exactly
    /// like any other file selection.
    var selectedClipId: String?

    // MARK: Errors

    var presentedError: PresentableError?

    // MARK: Bookkeeping

    private var didLaunch = false
    private static let recentsKey = "recentLibraries"
    private static let maxRecents = 10

    init() {
        recentLibraries = Self.loadRecents()
    }

    // MARK: Launch

    /// Called once, on the root view's first appearance: reopen the most
    /// recent library if it's still there, otherwise the welcome screen
    /// (driven by `bundle == nil`) stays up.
    func launchIfNeeded() {
        guard !didLaunch else { return }
        didLaunch = true
        pruneDeadRecents()
        if let mostRecent = recentLibraries.first {
            open(path: mostRecent)
        }
    }

    // MARK: Opening / creating / closing

    func open(path: String) {
        open(url: URL(fileURLWithPath: path))
    }

    func open(url: URL) {
        do {
            setBundle(try LibraryBundle.open(url: url))
        } catch {
            presentError(error)
        }
    }

    func create(url: URL) {
        do {
            setBundle(try LibraryBundle.create(at: url))
        } catch {
            presentError(error)
        }
    }

    func closeLibrary() {
        if let thumbnailService {
            Task { await thumbnailService.stop() }
        }
        bundle = nil
        queries = nil
        engine = nil
        thumbnailService = nil
        volumeMonitor = nil
        jobTransitionWatcher?.stop()
        jobTransitionWatcher = nil
        interruptedJobIds = []
        resetSelection()
    }

    private func setBundle(_ bundle: LibraryBundle) {
        self.bundle = bundle
        let queries = LibraryQueries(dbPool: bundle.dbPool)
        self.queries = queries
        // V2-M5: chunk size / per-job file concurrency / max concurrent jobs come
        // from `AppSettings` at the moment the library opens — changing them in
        // Settings afterward only takes effect on the next open, per that type's
        // doc (`CopyEngine` has no reconfigure-in-place API).
        let engine = CopyEngine(bundle: bundle, config: AppSettings.shared.makeCopyEngineConfig())
        self.engine = engine
        let thumbnailService = ThumbnailService(dbPool: bundle.dbPool, thumbnailsURL: bundle.thumbnailsURL)
        self.thumbnailService = thumbnailService
        Task { await thumbnailService.start() }
        self.volumeMonitor = VolumeMonitor(queries: queries, engine: engine, notifier: notifier)
        let jobTransitionWatcher = JobTransitionWatcher(
            queries: queries, notifier: notifier,
            onEjectFailure: { [weak self] message in self?.presentedError = PresentableError(message: message) }
        )
        jobTransitionWatcher.start(dbPool: bundle.dbPool)
        self.jobTransitionWatcher = jobTransitionWatcher
        resetSelection()
        addToRecents(bundle.bundleURL.path)

        // `recoverInterruptedJobs` is synchronous work on the engine actor, but
        // any cross-actor call from a non-isolated context is awaited — hence
        // the detached task rather than blocking `setBundle` itself.
        Task { await self.checkForInterruptedJobs(engine: engine) }
    }

    /// Wakes the thumbnail service immediately after registering new files
    /// (`createJob`) rather than waiting out its idle-poll cadence. Called by the
    /// new-offload sheet and "Re-run" right after `engine.start(jobId:)`.
    func kickThumbnails() {
        guard let thumbnailService else { return }
        Task { await thumbnailService.kick() }
    }

    private func checkForInterruptedJobs(engine: CopyEngine) async {
        guard let ids = try? await engine.recoverInterruptedJobs(), !ids.isEmpty else { return }
        // Guard against a library switch racing ahead of this recovery check.
        guard self.engine === engine else { return }
        interruptedJobIds = ids
    }

    /// "Resume All" from the crash-recovery prompt.
    func resumeAllInterruptedJobs() {
        guard let engine else { return }
        let ids = interruptedJobIds
        interruptedJobIds = []
        Task {
            for id in ids {
                try? await engine.resume(jobId: id)
            }
        }
    }

    /// "Later" from the crash-recovery prompt: leaves the jobs `.paused`,
    /// resumable later from the Transfer view's active-jobs list.
    func dismissInterruptedJobsPrompt() {
        interruptedJobIds = []
    }

    private func resetSelection() {
        selectedFolderId = LibraryBundle.rootFolderID
        selectedAssetId = nil
        selectedFileIds = []
        selectedFileRecords = []
        selectedClipId = nil
    }

    // MARK: Errors

    func presentError(_ error: Error) {
        presentedError = PresentableError(message: Self.message(for: error))
    }

    private static func message(for error: Error) -> String {
        if let libraryError = error as? LibraryError {
            switch libraryError {
            case let .bundleNotFound(url):
                return "No library was found at \(url.path)."
            case let .bundleAlreadyExists(url):
                return "A library already exists at \(url.path)."
            case let .notADirectory(url):
                return "\(url.path) is not a library — it isn't a directory."
            case .folderNotEmpty:
                return "That folder still contains subfolders or assets. Remove them first."
            case .cannotDeleteRoot:
                return "The root folder can't be deleted."
            case .notFound:
                return "That item no longer exists — it may have been deleted elsewhere."
            }
        }
        return error.localizedDescription
    }

    // MARK: Recents

    private func addToRecents(_ path: String) {
        recentLibraries.removeAll { $0 == path }
        recentLibraries.insert(path, at: 0)
        if recentLibraries.count > Self.maxRecents {
            recentLibraries.removeLast(recentLibraries.count - Self.maxRecents)
        }
        saveRecents()
    }

    private func pruneDeadRecents() {
        recentLibraries = recentLibraries.filter { FileManager.default.fileExists(atPath: $0) }
        saveRecents()
    }

    private func saveRecents() {
        UserDefaults.standard.set(recentLibraries, forKey: Self.recentsKey)
    }

    private static func loadRecents() -> [String] {
        UserDefaults.standard.stringArray(forKey: recentsKey) ?? []
    }

    // MARK: NSPanel-driven actions (File menu + welcome screen)

    /// Simplification: rather than registering a custom `UTType` for
    /// `.offloadlib` (which would need an `Info.plist` entry SPM's plain
    /// executable target doesn't have), we just force the extension onto
    /// whatever path the save panel returns.
    func presentCreatePanel() {
        let panel = NSSavePanel()
        panel.title = "Create Library"
        panel.nameFieldStringValue = "Untitled.offloadlib"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension.lowercased() != "offloadlib" {
            url = url.deletingPathExtension().appendingPathExtension("offloadlib")
        }
        create(url: url)
    }

    /// Simplification: since `.offloadlib` isn't a registered document type,
    /// `NSOpenPanel` shows it as a plain folder. Choosing directories (without
    /// requiring the user to descend into them) is sufficient to pick one.
    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Library"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url: url)
    }
}
