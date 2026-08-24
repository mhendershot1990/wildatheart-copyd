import Foundation

/// Pure geometry for resizable multi-pane split layouts.
///
/// Placement note (V2-M9): this lives in `LibraryKit` — a plain data/logic
/// module with no SwiftUI dependency — purely so `LibraryKitTests` can unit
/// test the clamping/redistribution math directly, with no host view or
/// window involved. The SwiftUI-facing consumers, `ProportionalHSplit` /
/// `ProportionalVSplit`, live in the app target at
/// `Sources/Offload/DesignSystem/ProportionalSplit.swift` and just call
/// through to this type.
///
/// A `SplitMath` describes one row (or column) of panes: how many there are,
/// each one's minimum width in points, each one's optional maximum width as
/// a fraction of the total, and the current proportional split (fractions
/// summing to ~1.0). It never touches SwiftUI geometry types directly —
/// everything is plain `CGFloat`.
public struct SplitMath: Equatable, Sendable {
    public var minPoints: [CGFloat]
    public var maxFraction: [CGFloat?]
    public var fractions: [CGFloat]

    public init(minPoints: [CGFloat], maxFraction: [CGFloat?], fractions: [CGFloat]) {
        precondition(
            minPoints.count == maxFraction.count && maxFraction.count == fractions.count,
            "SplitMath: minPoints, maxFraction, and fractions must all have the same count"
        )
        self.minPoints = minPoints
        self.maxFraction = maxFraction
        self.fractions = fractions
    }

    public var paneCount: Int { fractions.count }

    // MARK: Resolved widths

    /// Converts `fractions` into concrete pane widths for `total` points of
    /// available space, honoring every pane's `minPoints` floor and optional
    /// `maxFraction` ceiling.
    ///
    /// Algorithm:
    /// 1. Degenerate case: if the sum of every pane's minimum already meets
    ///    or exceeds `total`, there's no room to honor every minimum in
    ///    full — every minimum is scaled down by the same factor so they
    ///    still sum to exactly `total`, and fractions are ignored entirely
    ///    (there's nothing proportional left to preserve).
    /// 2. Otherwise, start from `fractions[i] * total`, then repeatedly: any
    ///    pane below its min or above its max gets pinned to that bound, and
    ///    the resulting deficit/surplus is redistributed across the
    ///    still-unpinned panes in proportion to their current width. This
    ///    repeats (at most once per pane) since pushing that surplus/deficit
    ///    onto the remaining panes can itself push one of them past its own
    ///    bound — the loop converges once every pane is either pinned or
    ///    within bounds. The result always sums to `total` (mins/maxes
    ///    consume some of it; redistribution accounts for exactly the rest).
    public func resolvedWidths(total: CGFloat) -> [CGFloat] {
        let n = fractions.count
        guard n > 0, total > 0 else { return Array(repeating: 0, count: n) }

        let minSum = minPoints.reduce(0, +)
        if minSum >= total {
            guard minSum > 0 else { return Array(repeating: total / CGFloat(n), count: n) }
            let scale = total / minSum
            return minPoints.map { $0 * scale }
        }

        var widths = fractions.map { $0 * total }
        var pinned = Array(repeating: false, count: n)

        for _ in 0..<n {
            var overflow: CGFloat = 0
            var pinnedAny = false
            for i in 0..<n where !pinned[i] {
                let maxWidth = maxFraction[i].map { $0 * total } ?? .greatestFiniteMagnitude
                let minWidth = minPoints[i]
                if widths[i] < minWidth {
                    overflow -= (minWidth - widths[i])
                    widths[i] = minWidth
                    pinned[i] = true
                    pinnedAny = true
                } else if widths[i] > maxWidth {
                    overflow += (widths[i] - maxWidth)
                    widths[i] = maxWidth
                    pinned[i] = true
                    pinnedAny = true
                }
            }
            if overflow == 0 { break }

            let unpinnedIndices = (0..<n).filter { !pinned[$0] }
            guard !unpinnedIndices.isEmpty else { break }
            let unpinnedTotal = unpinnedIndices.reduce(CGFloat(0)) { $0 + widths[$1] }
            if unpinnedTotal > 0 {
                for i in unpinnedIndices {
                    widths[i] += overflow * (widths[i] / unpinnedTotal)
                }
            } else {
                let share = overflow / CGFloat(unpinnedIndices.count)
                for i in unpinnedIndices { widths[i] += share }
            }
            if !pinnedAny { break }
        }

        return widths.map { max(0, $0) }
    }

    // MARK: Dragging a divider

    /// New fractions after dragging the divider between pane `index` and
    /// pane `index + 1` by `delta` points (positive = divider moves
    /// right/down, growing pane `index` and shrinking pane `index + 1`).
    ///
    /// Only those two panes' fractions change — every other pane's fraction
    /// is returned exactly as it was passed in, so the drag never disturbs
    /// panes it didn't touch. The pair's combined width is conserved, so the
    /// returned fractions still sum to the same total the input did (~1.0),
    /// modulo floating-point rounding.
    ///
    /// The new split of the pair is clamped so neither pane goes below its
    /// own `minPoints` nor above its own `maxFraction`. If the pair's total
    /// width is too small to satisfy both minimums (or too large to satisfy
    /// both maximums) at once — a degenerate case — the pair is split
    /// proportionally to the two minimums instead of picking one bound
    /// arbitrarily.
    public func draggingDivider(index: Int, byDelta delta: CGFloat, total: CGFloat) -> [CGFloat] {
        let n = fractions.count
        guard n > 1, index >= 0, index + 1 < n, total > 0 else { return fractions }

        let leftIndex = index
        let rightIndex = index + 1

        let pairWidth = (fractions[leftIndex] + fractions[rightIndex]) * total
        let leftMinWidth = minPoints[leftIndex]
        let rightMinWidth = minPoints[rightIndex]
        let leftMaxWidth = maxFraction[leftIndex].map { $0 * total } ?? pairWidth
        let rightMaxWidth = maxFraction[rightIndex].map { $0 * total } ?? pairWidth

        var lowerBound = max(leftMinWidth, pairWidth - rightMaxWidth)
        var upperBound = min(leftMaxWidth, pairWidth - rightMinWidth)
        if lowerBound > upperBound {
            let minsSum = leftMinWidth + rightMinWidth
            let split = minsSum > 0 ? pairWidth * (leftMinWidth / minsSum) : pairWidth / 2
            lowerBound = split
            upperBound = split
        }

        let currentLeftWidth = fractions[leftIndex] * total
        let newLeftWidth = min(max(currentLeftWidth + delta, lowerBound), upperBound)
        let newRightWidth = pairWidth - newLeftWidth

        var newFractions = fractions
        newFractions[leftIndex] = total > 0 ? newLeftWidth / total : 0
        newFractions[rightIndex] = total > 0 ? newRightWidth / total : 0
        return newFractions
    }
}

/// Codec for persisting a `SplitMath` fraction array as a single
/// `@AppStorage`-friendly `String` (comma-joined) — `@AppStorage` has no
/// native `[CGFloat]` storage, and this is the simplest lossless stand-in.
/// Kept alongside `SplitMath` for the same testability reason.
public enum SplitFractionsCodec {
    public static func encode(_ fractions: [CGFloat]) -> String {
        fractions.map { String(Double($0)) }.joined(separator: ",")
    }

    /// `nil` for an empty string or any component that doesn't parse as a
    /// `Double` — callers fall back to their own default fractions in that
    /// case (first launch, corrupted defaults, etc.).
    public static func decode(_ string: String) -> [CGFloat]? {
        guard !string.isEmpty else { return nil }
        var result: [CGFloat] = []
        for part in string.split(separator: ",") {
            guard let value = Double(part) else { return nil }
            result.append(CGFloat(value))
        }
        return result.isEmpty ? nil : result
    }
}
