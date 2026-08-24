import Foundation

/// Everything a report's summary page needs about "who produced this and
/// when" that `LibraryKit` itself must never read directly:
/// `AppSettings.operatorName` lives in `UserDefaults` (an `Offload`-target
/// concern), and the app version string comes from `CopyEngineKit.
/// MHLWriter.toolVersion`/bundle info the caller already has on hand.
/// `LibraryKit` only ever renders whatever this struct is handed — per the
/// milestone's "LibraryKit must not read UserDefaults" instruction.
public struct ReportContext: Sendable {
    public var appName: String
    public var appVersion: String
    public var libraryName: String
    public var generatedAt: Date
    /// `AppSettings.operatorName`, if the user has set one. `nil`/empty omits
    /// the "Operator" line from the summary page.
    public var operatorName: String?

    public init(
        appName: String,
        appVersion: String,
        libraryName: String,
        generatedAt: Date = Date(),
        operatorName: String? = nil
    ) {
        self.appName = appName
        self.appVersion = appVersion
        self.libraryName = libraryName
        self.generatedAt = generatedAt
        self.operatorName = operatorName
    }
}
