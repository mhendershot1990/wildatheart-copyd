import SwiftUI

/// V2-M9: the app's dark-only design tokens — colors, spacing, corner radii,
/// and text styles for the "pro film tool" look (dark chrome, amber accent).
/// This milestone only wires these into layout/chrome (`ShellView`,
/// `ProjectLibraryView`, `TransferView`, the pane scaffolding); a broad
/// sweep of every row/table/sheet onto these tokens is the next milestone.
enum Theme {
    // MARK: Colors

    /// The window's own background, behind everything else.
    static let bgBase = Color(red: 0.075, green: 0.075, blue: 0.082)
    /// A pane's background (sidebar, list panes, top bar's siblings).
    static let bgPanel = Color(red: 0.106, green: 0.106, blue: 0.118)
    /// Raised surfaces above a panel: the top bar, cards, hovered rows.
    static let bgElevated = Color(red: 0.137, green: 0.137, blue: 0.153)

    /// Hairline rules between panes/rows.
    static let strokeDivider = Color.white.opacity(0.08)

    static let textPrimary = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.55)
    static let textTertiary = Color.white.opacity(0.35)

    /// The one accent color: amber, tuned for a dark background (kept a
    /// little soft rather than pure/saturated so it doesn't glare next to
    /// near-black panels).
    static let accent = Color(red: 0.96, green: 0.65, blue: 0.14)
    /// Selection fill — `accent` at low opacity, usable as a row/tile
    /// background without fighting the row's own text color.
    static let selection = accent.opacity(0.18)

    static let statusVerified = Color(red: 0.36, green: 0.78, blue: 0.42)
    static let statusFailed = Color(red: 0.92, green: 0.36, blue: 0.35)
    static let statusPaused = accent
    static let statusRunning = accent
    static let statusNeutral = Color.white.opacity(0.45)

    // MARK: Spacing

    static let s1: CGFloat = 4
    static let s2: CGFloat = 8
    static let s3: CGFloat = 12
    static let s4: CGFloat = 16
    static let s5: CGFloat = 24

    // MARK: Radii

    static let rSmall: CGFloat = 4
    static let rMed: CGFloat = 6
    static let rLarge: CGFloat = 10

    // MARK: Fonts

    /// Uppercase pane-header label — apply `.textCase(.uppercase)` and a
    /// touch of `.tracking(_:)` at the call site (`Font` alone can't carry
    /// either), e.g. via `PaneHeader` below.
    static let paneHeader = Font.system(size: 11, weight: .semibold)
    static let rowTitle = Font.system(size: 13, weight: .medium)
    static let meta = Font.system(size: 11, weight: .regular)
    static let mono = Font.system(size: 12, weight: .regular, design: .monospaced)
}
