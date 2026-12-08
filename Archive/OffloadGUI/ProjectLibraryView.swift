import LibraryKit
import SwiftUI

/// The "Project Library" tab: three resizable horizontal panes.
///
/// V2-M9: now backed by `ProportionalHSplit` instead of a raw
/// `GeometryReader` + SwiftUI `HSplitView` — the previous approach re-seeded
/// its `idealWidth` fractions on every window resize (since `idealWidth` is
/// just a one-time hint, not an enforced proportion) and never persisted the
/// user's drag. `ProportionalHSplit` keeps the split as actual fractions of
/// the available width across resizes, and this view persists them under
/// `"library.splitFractions"` so they survive a relaunch.
struct ProjectLibraryView: View {
    @AppStorage("library.splitFractions") private var storedFractions = Self.defaultFractionsString

    private static let defaultFractions: [CGFloat] = [0.2, 0.6, 0.2]
    private static let defaultFractionsString = SplitFractionsCodec.encode(defaultFractions)

    var body: some View {
        ProportionalHSplit(
            fractions: splitFractionsBinding(stored: $storedFractions, default: Self.defaultFractions),
            minPoints: [180, 320, 180],
            maxFraction: [0.5, nil, 0.5],
            panes: [
                AnyView(FolderTreeView()),
                AnyView(MiddlePaneView()),
                AnyView(FileDetailPane()),
            ]
        )
    }
}
