import CopyEngineKit
import LibraryKit
import SwiftUI

/// V2-M5: the app's `Settings` scene — a single form editing `AppSettings`
/// (`@Observable`, `UserDefaults`-backed) directly; no local `@State` copy or
/// explicit save step, matching every other settings-driven view in this app.
struct SettingsView: View {
    @Bindable private var settings = AppSettings.shared

    private static let optionalAlgorithms: [HashAlgorithm] = [.xxh3_64, .md5, .sha1, .sha256, .c4]

    var body: some View {
        Form {
            Section("Identity") {
                TextField("Operator name", text: $settings.operatorName)
                Text("Recorded as the ASC-MHL manifest's operator, alongside this Mac's hostname.")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }

            Section("New offload defaults") {
                HStack(spacing: 16) {
                    Toggle("xxh64", isOn: .constant(true)).disabled(true)
                    ForEach(Self.optionalAlgorithms, id: \.self) { algo in
                        Toggle(algo.displayName, isOn: binding(for: algo))
                    }
                }
                Picker("Verify", selection: $settings.defaultVerifyMode) {
                    Text("Standard").tag(VerifyMode.standard)
                    Text("Paranoid (re-read source)").tag(VerifyMode.paranoid)
                }
                Picker("Preserve attributes", selection: $settings.defaultPreserveAttributes) {
                    Text("None").tag(AttributePreservation.none)
                    Text("Dates + permissions").tag(AttributePreservation.datesPerms)
                    Text("Full (+ extended attributes)").tag(AttributePreservation.full)
                }
                Stepper("Retries on failure: \(settings.defaultMaxRetries)", value: $settings.defaultMaxRetries, in: 1...10)
            }

            Section("Performance") {
                Stepper("Chunk size: \(settings.chunkSizeMiB) MiB", value: $settings.chunkSizeMiB, in: 1...64)
                Stepper(
                    "Files copied per job at once: \(settings.filesPerJobConcurrency)",
                    value: $settings.filesPerJobConcurrency, in: 1...16
                )
                Stepper(
                    "Jobs running at once: \(settings.maxConcurrentJobs)",
                    value: $settings.maxConcurrentJobs, in: 1...8
                )
                Picker("Write safety", selection: $settings.syncPolicy) {
                    Text("Per-file flush (safest)").tag(SyncPolicy.perFile)
                    Text("Per-job flush (default)").tag(SyncPolicy.perJob)
                    Text("No flush").tag(SyncPolicy.none)
                }
                Toggle("Allow jobs sharing a source to run in parallel", isOn: $settings.allowSharedSourceParallelJobs)
                Text("Performance changes take effect the next time a library is opened.")
                    .font(Theme.meta)
                    .foregroundStyle(Theme.textSecondary)
            }

            Section("Notifications") {
                Toggle("Job completed", isOn: $settings.notifyOnCompleted)
                Toggle("Job failed", isOn: $settings.notifyOnFailed)
                Toggle("Job suspended (volume removed)", isOn: $settings.notifyOnSuspended)
            }
        }
        .padding(Theme.s4)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func binding(for algo: HashAlgorithm) -> Binding<Bool> {
        Binding(
            get: { settings.defaultHashAlgos.contains(algo) },
            set: { isOn in
                if isOn { settings.defaultHashAlgos.insert(algo) } else { settings.defaultHashAlgos.remove(algo) }
            }
        )
    }
}
