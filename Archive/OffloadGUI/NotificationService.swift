import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif

/// V2-M7 §3: posts a user notification for a job completing/failing/being
/// suspended. Behind a protocol so `AppModel` can substitute a no-op
/// implementation when a real one isn't safe to use.
///
/// `UNUserNotificationCenter` requires a proper app-bundle identity
/// (`Bundle.main.bundleIdentifier`) — a bare `swift run`/`.build/debug`
/// executable (this project's only way to launch, per the README) has none,
/// and calling `UNUserNotificationCenter.current()` in that environment can
/// throw/crash. `JobNotifier.make()` is the one place that decides which
/// implementation is safe to construct; every caller just posts through the
/// protocol without needing to know which one it got.
protocol JobNotifier: Sendable {
    func post(title: String, body: String)
}

/// No-op implementation used whenever this process has no bundle identifier.
/// Logs to stderr instead of touching `UNUserNotificationCenter` at all, so
/// the notification is still visible (e.g. in a terminal running `swift run`)
/// even though no banner can be shown.
struct LoggingJobNotifier: JobNotifier {
    func post(title: String, body: String) {
        FileHandle.standardError.write(Data("[notification] \(title): \(body)\n".utf8))
    }
}

#if canImport(UserNotifications)
/// Real implementation — only ever constructed by `JobNotifier.make()` when
/// `Bundle.main.bundleIdentifier != nil`. Requests authorization lazily, once,
/// on the first notification it's ever asked to post (rather than eagerly at
/// launch) — simplest correct choice: nothing needs a notification permission
/// until a job actually finishes.
final class UserNotificationJobNotifier: JobNotifier, @unchecked Sendable {
    private let center = UNUserNotificationCenter.current()
    private let lock = NSLock()
    private var didRequestAuthorization = false

    func post(title: String, body: String) {
        requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { _ in }
    }

    private func requestAuthorizationIfNeeded() {
        lock.lock()
        let shouldRequest = !didRequestAuthorization
        didRequestAuthorization = true
        lock.unlock()
        guard shouldRequest else { return }
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}
#endif

enum JobNotifierFactory {
    /// The one decision point for which `JobNotifier` is safe to use in this
    /// process — see this file's top-level doc.
    static func make() -> JobNotifier {
        #if canImport(UserNotifications)
        if Bundle.main.bundleIdentifier != nil {
            return UserNotificationJobNotifier()
        }
        #endif
        return LoggingJobNotifier()
    }
}
