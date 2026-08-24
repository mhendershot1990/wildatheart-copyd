import CopyEngineKit
import Foundation
import LibraryKit
import Observation

/// V2-M5: app-wide, `UserDefaults`-backed defaults for new jobs and the copy
/// engine's tunables, edited via the `Settings` scene (`SettingsView`).
///
/// Read at two different times, per the milestone's note: `NewOffloadSheet`
/// reads these fresh every time it's opened (so a settings change is
/// reflected the very next "New Offload…"), while `AppModel` only reads
/// `chunkSizeMiB`/`filesPerJobConcurrency`/`maxConcurrentJobs` once, when it
/// builds the `CopyEngineConfig` for a newly-opened library — changing those
/// three requires closing and reopening the library to take effect. Simplest
/// correct choice for M5 (noted per the milestone): `CopyEngine` has no API to
/// reconfigure itself once created, and rebuilding it out from under a
/// possibly-running job is a bigger change than this milestone calls for.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private let defaults: UserDefaults

    // MARK: Keys

    private enum Key {
        static let operatorName = "settings.operatorName"
        static let defaultHashAlgos = "settings.defaultHashAlgos"
        static let defaultVerifyMode = "settings.defaultVerifyMode"
        static let chunkSizeMiB = "settings.chunkSizeMiB"
        static let filesPerJobConcurrency = "settings.filesPerJobConcurrency"
        static let maxConcurrentJobs = "settings.maxConcurrentJobs"
        static let syncPolicy = "settings.syncPolicy"
        static let allowSharedSourceParallelJobs = "settings.allowSharedSourceParallelJobs"
        static let defaultMaxRetries = "settings.defaultMaxRetries"
        static let defaultPreserveAttributes = "settings.defaultPreserveAttributes"
        static let notifyOnCompleted = "settings.notifyOnCompleted"
        static let notifyOnFailed = "settings.notifyOnFailed"
        static let notifyOnSuspended = "settings.notifyOnSuspended"
    }

    // MARK: Values

    /// Used as the MHL `<username>` creatorinfo element for jobs going
    /// forward (alongside, never replacing, `hostname`). Empty by default —
    /// no element written until the user sets one.
    var operatorName: String {
        didSet { defaults.set(operatorName, forKey: Key.operatorName) }
    }

    /// Extra algorithms (beyond the always-on `xxh64`) newly-opened
    /// `NewOffloadSheet` instances default their checkboxes to.
    var defaultHashAlgos: Set<HashAlgorithm> {
        didSet { defaults.set(defaultHashAlgos.map(\.rawValue), forKey: Key.defaultHashAlgos) }
    }

    var defaultVerifyMode: VerifyMode {
        didSet { defaults.set(defaultVerifyMode.rawValue, forKey: Key.defaultVerifyMode) }
    }

    /// `CopyEngineConfig.chunkSize`'s default, in MiB.
    var chunkSizeMiB: Int {
        didSet { defaults.set(chunkSizeMiB, forKey: Key.chunkSizeMiB) }
    }

    /// `CopyEngineConfig.maxConcurrentFiles`'s default.
    var filesPerJobConcurrency: Int {
        didSet { defaults.set(filesPerJobConcurrency, forKey: Key.filesPerJobConcurrency) }
    }

    /// `CopyEngineConfig.maxConcurrentJobs`'s default.
    var maxConcurrentJobs: Int {
        didSet { defaults.set(maxConcurrentJobs, forKey: Key.maxConcurrentJobs) }
    }

    /// V2-M8: `CopyEngineConfig.syncPolicy`'s default — the "Write safety"
    /// picker in `SettingsView`.
    var syncPolicy: SyncPolicy {
        didSet { defaults.set(syncPolicy.rawValue, forKey: Key.syncPolicy) }
    }

    /// V2-M8: `CopyEngineConfig.allowSharedSourceParallelJobs`'s default.
    var allowSharedSourceParallelJobs: Bool {
        didSet { defaults.set(allowSharedSourceParallelJobs, forKey: Key.allowSharedSourceParallelJobs) }
    }

    /// `CopyJobRecord.maxRetries`'s default for newly-created jobs.
    var defaultMaxRetries: Int {
        didSet { defaults.set(defaultMaxRetries, forKey: Key.defaultMaxRetries) }
    }

    /// `CopyJobRecord.preserveAttributes`'s default for newly-created jobs.
    var defaultPreserveAttributes: AttributePreservation {
        didSet { defaults.set(defaultPreserveAttributes.rawValue, forKey: Key.defaultPreserveAttributes) }
    }

    /// Stored now; acted upon starting V2-M7 (job-completion notifications).
    var notifyOnCompleted: Bool {
        didSet { defaults.set(notifyOnCompleted, forKey: Key.notifyOnCompleted) }
    }

    var notifyOnFailed: Bool {
        didSet { defaults.set(notifyOnFailed, forKey: Key.notifyOnFailed) }
    }

    var notifyOnSuspended: Bool {
        didSet { defaults.set(notifyOnSuspended, forKey: Key.notifyOnSuspended) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        operatorName = defaults.string(forKey: Key.operatorName) ?? ""

        if let storedAlgos = defaults.stringArray(forKey: Key.defaultHashAlgos) {
            defaultHashAlgos = Set(storedAlgos.compactMap(HashAlgorithm.init(rawValue:)))
        } else {
            defaultHashAlgos = []
        }

        if let storedVerifyMode = defaults.string(forKey: Key.defaultVerifyMode),
           let verifyMode = VerifyMode(rawValue: storedVerifyMode) {
            defaultVerifyMode = verifyMode
        } else {
            defaultVerifyMode = .standard
        }

        let storedChunkSizeMiB = defaults.object(forKey: Key.chunkSizeMiB) as? Int
        chunkSizeMiB = storedChunkSizeMiB ?? 8

        let storedFilesPerJobConcurrency = defaults.object(forKey: Key.filesPerJobConcurrency) as? Int
        filesPerJobConcurrency = storedFilesPerJobConcurrency ?? 4

        let storedMaxConcurrentJobs = defaults.object(forKey: Key.maxConcurrentJobs) as? Int
        maxConcurrentJobs = storedMaxConcurrentJobs ?? 3

        if let storedSyncPolicy = defaults.string(forKey: Key.syncPolicy),
           let syncPolicyValue = SyncPolicy(rawValue: storedSyncPolicy) {
            syncPolicy = syncPolicyValue
        } else {
            syncPolicy = .perJob
        }

        allowSharedSourceParallelJobs = (defaults.object(forKey: Key.allowSharedSourceParallelJobs) as? Bool) ?? false

        let storedDefaultMaxRetries = defaults.object(forKey: Key.defaultMaxRetries) as? Int
        defaultMaxRetries = storedDefaultMaxRetries ?? 1

        if let storedPreserveAttributes = defaults.string(forKey: Key.defaultPreserveAttributes),
           let preserveAttributes = AttributePreservation(rawValue: storedPreserveAttributes) {
            defaultPreserveAttributes = preserveAttributes
        } else {
            defaultPreserveAttributes = .datesPerms
        }

        notifyOnCompleted = (defaults.object(forKey: Key.notifyOnCompleted) as? Bool) ?? true
        notifyOnFailed = (defaults.object(forKey: Key.notifyOnFailed) as? Bool) ?? true
        notifyOnSuspended = (defaults.object(forKey: Key.notifyOnSuspended) as? Bool) ?? true
    }

    /// Builds the `CopyEngineConfig` a newly-opened library's `CopyEngine`
    /// should use, from these settings' current values — see this type's doc
    /// for why later setting changes don't retroactively affect an
    /// already-created engine.
    func makeCopyEngineConfig() -> CopyEngineConfig {
        CopyEngineConfig(
            chunkSize: max(1, chunkSizeMiB) * 1024 * 1024,
            maxConcurrentFiles: max(1, filesPerJobConcurrency),
            maxConcurrentJobs: max(1, maxConcurrentJobs),
            syncPolicy: syncPolicy,
            allowSharedSourceParallelJobs: allowSharedSourceParallelJobs,
            operatorName: operatorName.isEmpty ? nil : operatorName
        )
    }
}
