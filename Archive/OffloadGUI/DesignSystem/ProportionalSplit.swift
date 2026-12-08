import AppKit
import LibraryKit
import SwiftUI

/// V2-M9: the app's own resizable multi-pane layout, replacing SwiftUI's
/// `HSplitView`/`VSplitView` (used previously by `ProjectLibraryView` and
/// `TransferView`) with exact, persistable pane geometry. All of the actual
/// clamping/redistribution math lives in `LibraryKit.SplitMath` (see
/// `Sources/LibraryKit/SplitMath.swift`) so it can be unit tested without a
/// host view — these two types are just the SwiftUI-facing shell around it:
/// a `GeometryReader` for the available space, one child view per pane sized
/// to `SplitMath.resolvedWidths(total:)`, and a thin draggable divider
/// between each adjacent pair that feeds `SplitMath.draggingDivider` back
/// into the caller's `@Binding` fractions.
///
/// Deviation: panes are passed as a plain `[AnyView]` array (built with
/// `AnyView(...)` literals at the call site) rather than a custom
/// `@ViewBuilder`. SwiftUI has no built-in way to build a `[AnyView]` from a
/// variadic view builder, and every call site in this milestone (3 panes in
/// `ProjectLibraryView`, 2 in `TransferView`'s two splits) is a short fixed
/// list, so a small array literal is simpler and lower-risk than a
/// hand-rolled parameter-pack result builder for the same effect.

/// One divider drag's progress, expressed as the axis-appropriate component
/// of the gesture's translation from where the drag started.
enum SplitDragPhase {
    case changed(CGFloat)
    case ended
}

/// Horizontally arranged panes ("Project Library"'s three columns,
/// "Transfer"'s left-column/detail-pane split) with a thin vertical divider
/// between each adjacent pair.
struct ProportionalHSplit: View {
    @Binding var fractions: [CGFloat]
    let minPoints: [CGFloat]
    let maxFraction: [CGFloat?]
    let panes: [AnyView]

    /// The fractions as they stood when the *current* divider drag began —
    /// `nil` when no drag is in progress. Each `.changed` event recomputes
    /// fractions from this fixed snapshot (not from the live, already-updated
    /// `fractions`), since `SplitMath.draggingDivider`'s `byDelta` is the
    /// gesture's cumulative translation from its own start, not a per-frame
    /// increment — reapplying it against a snapshot avoids double-counting.
    @State private var dragBaseFractions: [CGFloat]?

    var body: some View {
        GeometryReader { geometry in
            let total = geometry.size.width
            let widths = SplitMath(minPoints: minPoints, maxFraction: maxFraction, fractions: fractions)
                .resolvedWidths(total: total)

            HStack(spacing: 0) {
                ForEach(panes.indices, id: \.self) { index in
                    panes[index]
                        .frame(width: max(0, widths[index]), height: geometry.size.height)
                        .clipped()

                    if index < panes.count - 1 {
                        HSplitDividerHandle { phase in
                            handle(dividerIndex: index, phase: phase, total: total)
                        }
                    }
                }
            }
            .frame(width: total, height: geometry.size.height, alignment: .leading)
        }
    }

    private func handle(dividerIndex: Int, phase: SplitDragPhase, total: CGFloat) {
        switch phase {
        case let .changed(translation):
            let base = dragBaseFractions ?? fractions
            if dragBaseFractions == nil { dragBaseFractions = base }
            fractions = SplitMath(minPoints: minPoints, maxFraction: maxFraction, fractions: base)
                .draggingDivider(index: dividerIndex, byDelta: translation, total: total)
        case .ended:
            dragBaseFractions = nil
        }
    }
}

/// Vertically stacked panes (`TransferView`'s active-jobs-over-history left
/// column) with a thin horizontal divider between each adjacent pair.
struct ProportionalVSplit: View {
    @Binding var fractions: [CGFloat]
    let minPoints: [CGFloat]
    let maxFraction: [CGFloat?]
    let panes: [AnyView]

    @State private var dragBaseFractions: [CGFloat]?

    var body: some View {
        GeometryReader { geometry in
            let total = geometry.size.height
            let heights = SplitMath(minPoints: minPoints, maxFraction: maxFraction, fractions: fractions)
                .resolvedWidths(total: total)

            VStack(spacing: 0) {
                ForEach(panes.indices, id: \.self) { index in
                    panes[index]
                        .frame(width: geometry.size.width, height: max(0, heights[index]))
                        .clipped()

                    if index < panes.count - 1 {
                        VSplitDividerHandle { phase in
                            handle(dividerIndex: index, phase: phase, total: total)
                        }
                    }
                }
            }
            .frame(width: geometry.size.width, height: total, alignment: .top)
        }
    }

    private func handle(dividerIndex: Int, phase: SplitDragPhase, total: CGFloat) {
        switch phase {
        case let .changed(translation):
            let base = dragBaseFractions ?? fractions
            if dragBaseFractions == nil { dragBaseFractions = base }
            fractions = SplitMath(minPoints: minPoints, maxFraction: maxFraction, fractions: base)
                .draggingDivider(index: dividerIndex, byDelta: translation, total: total)
        case .ended:
            dragBaseFractions = nil
        }
    }
}

/// A 1pt vertical hairline (`Theme.strokeDivider`) centered in an 8pt-wide
/// invisible drag target, for `ProportionalHSplit`.
private struct HSplitDividerHandle: View {
    let onDrag: (SplitDragPhase) -> Void

    @State private var isCursorPushed = false

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 8)
            .contentShape(Rectangle())
            .overlay(Rectangle().fill(Theme.strokeDivider).frame(width: 1))
            .onHover { setCursor(active: $0) }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        setCursor(active: true)
                        onDrag(.changed(value.translation.width))
                    }
                    .onEnded { _ in
                        setCursor(active: false)
                        onDrag(.ended)
                    }
            )
    }

    private func setCursor(active: Bool) {
        if active {
            guard !isCursorPushed else { return }
            NSCursor.resizeLeftRight.push()
            isCursorPushed = true
        } else {
            guard isCursorPushed else { return }
            NSCursor.pop()
            isCursorPushed = false
        }
    }
}

/// A 1pt horizontal hairline centered in an 8pt-tall invisible drag target,
/// for `ProportionalVSplit`.
private struct VSplitDividerHandle: View {
    let onDrag: (SplitDragPhase) -> Void

    @State private var isCursorPushed = false

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: 8)
            .contentShape(Rectangle())
            .overlay(Rectangle().fill(Theme.strokeDivider).frame(height: 1))
            .onHover { setCursor(active: $0) }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        setCursor(active: true)
                        onDrag(.changed(value.translation.height))
                    }
                    .onEnded { _ in
                        setCursor(active: false)
                        onDrag(.ended)
                    }
            )
    }

    private func setCursor(active: Bool) {
        if active {
            guard !isCursorPushed else { return }
            NSCursor.resizeUpDown.push()
            isCursorPushed = true
        } else {
            guard isCursorPushed else { return }
            NSCursor.pop()
            isCursorPushed = false
        }
    }
}

/// Shared codec-backed persistence helper: reads/writes a `[CGFloat]`
/// fractions array through a `@AppStorage`-held comma-joined `String`
/// (`SplitFractionsCodec`, in `LibraryKit`), falling back to `defaultValue`
/// when the stored string is empty or unparseable (first launch, or a
/// corrupted/edited default). Callers hold the `String` in `@AppStorage` and
/// pass this computed `Binding` straight through to `ProportionalHSplit`/
/// `ProportionalVSplit`.
func splitFractionsBinding(stored: Binding<String>, default defaultValue: [CGFloat]) -> Binding<[CGFloat]> {
    Binding(
        get: { SplitFractionsCodec.decode(stored.wrappedValue) ?? defaultValue },
        set: { stored.wrappedValue = SplitFractionsCodec.encode($0) }
    )
}
