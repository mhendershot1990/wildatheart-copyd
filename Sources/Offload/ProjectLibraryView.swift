import SwiftUI

/// The "Project Library" tab: three resizable horizontal panes.
///
/// Deviation: uses SwiftUI's `HSplitView` directly rather than an
/// `NSSplitView`-backed `NSViewControllerRepresentable` — it gives
/// acceptable native drag-resizing out of the box, so the extra
/// AppKit-bridging layer wasn't needed. Initial widths are set to
/// roughly 1/5 · 3/5 · 1/5 of the window via `GeometryReader`; minimum
/// widths (180pt sides, 320pt middle) are enforced with `.frame(minWidth:)`
/// so a drag can't collapse a pane below something usable.
struct ProjectLibraryView: View {
    var body: some View {
        GeometryReader { geometry in
            HSplitView {
                FolderTreeView()
                    .frame(minWidth: 180, idealWidth: geometry.size.width * 0.2)
                MiddlePaneView()
                    .frame(minWidth: 320, idealWidth: geometry.size.width * 0.6)
                FileDetailPane()
                    .frame(minWidth: 180, idealWidth: geometry.size.width * 0.2)
            }
        }
    }
}
