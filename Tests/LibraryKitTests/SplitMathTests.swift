import XCTest
@testable import LibraryKit

final class SplitMathTests: XCTestCase {
    // MARK: - resolvedWidths

    func testResolvedWidthsProportionalWhenUnconstrained() {
        let math = SplitMath(
            minPoints: [0, 0, 0],
            maxFraction: [nil, nil, nil],
            fractions: [0.2, 0.6, 0.2]
        )
        let widths = math.resolvedWidths(total: 1000)
        XCTAssertEqual(widths, [200, 600, 200], accuracy: 0.001)
        XCTAssertEqual(widths.reduce(0, +), 1000, accuracy: 0.001)
    }

    func testResolvedWidthsFloorsAtMinPoints() {
        // Side panes want 10% each (100pt of 1000) but have a 180pt floor;
        // the middle pane must give up exactly what the sides gained.
        let math = SplitMath(
            minPoints: [180, 320, 180],
            maxFraction: [nil, nil, nil],
            fractions: [0.1, 0.8, 0.1]
        )
        let widths = math.resolvedWidths(total: 1000)
        XCTAssertEqual(widths[0], 180, accuracy: 0.001)
        XCTAssertEqual(widths[2], 180, accuracy: 0.001)
        XCTAssertEqual(widths[1], 640, accuracy: 0.001)
        XCTAssertEqual(widths.reduce(0, +), 1000, accuracy: 0.001)
    }

    func testResolvedWidthsClampsAtMaxFraction() {
        // Left pane wants 70% but is capped at 50%; the freed 20% must land
        // on the other two unconstrained panes, proportional to their
        // current share (0.2 : 0.1 -> 2:1 split of the 200pt surplus).
        let math = SplitMath(
            minPoints: [0, 0, 0],
            maxFraction: [0.5, nil, nil],
            fractions: [0.7, 0.2, 0.1]
        )
        let widths = math.resolvedWidths(total: 1000)
        XCTAssertEqual(widths[0], 500, accuracy: 0.001)
        XCTAssertEqual(widths.reduce(0, +), 1000, accuracy: 0.001)
        // Surplus of 200 split 2:1 between panes 1 and 2 (200 vs 100 current).
        XCTAssertEqual(widths[1], 200 + 200 * (2.0 / 3.0), accuracy: 0.5)
        XCTAssertEqual(widths[2], 100 + 200 * (1.0 / 3.0), accuracy: 0.5)
    }

    func testResolvedWidthsDegenerateSmallTotalScalesMinsProportionally() {
        // Total is smaller than the sum of every pane's minimum (180+320+180
        // = 680 > 400): every minimum is scaled down by the same factor so
        // they still sum to exactly `total`.
        let math = SplitMath(
            minPoints: [180, 320, 180],
            maxFraction: [nil, nil, nil],
            fractions: [0.2, 0.6, 0.2]
        )
        let widths = math.resolvedWidths(total: 400)
        let scale = 400.0 / 680.0
        XCTAssertEqual(widths[0], 180 * scale, accuracy: 0.001)
        XCTAssertEqual(widths[1], 320 * scale, accuracy: 0.001)
        XCTAssertEqual(widths[2], 180 * scale, accuracy: 0.001)
        XCTAssertEqual(widths.reduce(0, +), 400, accuracy: 0.001)
    }

    func testResolvedWidthsHandlesZeroTotalWithoutCrashing() {
        let math = SplitMath(minPoints: [180, 180], maxFraction: [nil, nil], fractions: [0.5, 0.5])
        XCTAssertEqual(math.resolvedWidths(total: 0), [0, 0])
    }

    // MARK: - draggingDivider

    func testDraggingDividerMovesOnlyTheAdjacentPair() {
        let math = SplitMath(
            minPoints: [0, 0, 0],
            maxFraction: [nil, nil, nil],
            fractions: [0.2, 0.5, 0.3]
        )
        let newFractions = math.draggingDivider(index: 0, byDelta: 100, total: 1000)
        // Pane 0 grows by 100pt (0.1 fraction), pane 1 shrinks by the same,
        // pane 2 (untouched by this divider) is exactly unchanged.
        XCTAssertEqual(newFractions[0], 0.3, accuracy: 0.0001)
        XCTAssertEqual(newFractions[1], 0.4, accuracy: 0.0001)
        XCTAssertEqual(newFractions[2], 0.3, accuracy: 0.0001)
        XCTAssertEqual(newFractions.reduce(0, +), 1.0, accuracy: 0.0001)
    }

    func testDraggingDividerClampsAtLeftMinPoints() {
        let math = SplitMath(
            minPoints: [180, 0],
            maxFraction: [nil, nil],
            fractions: [0.3, 0.7] // left pane starts at 300pt of 1000
        )
        // Try to shove the divider far left, well past the 180pt floor.
        let newFractions = math.draggingDivider(index: 0, byDelta: -1000, total: 1000)
        XCTAssertEqual(newFractions[0] * 1000, 180, accuracy: 0.001)
        XCTAssertEqual(newFractions.reduce(0, +), 1.0, accuracy: 0.0001)
    }

    func testDraggingDividerClampsAtRightMinPoints() {
        let math = SplitMath(
            minPoints: [0, 180],
            maxFraction: [nil, nil],
            fractions: [0.7, 0.3] // right pane starts at 300pt of 1000
        )
        // Try to shove the divider far right, well past the right pane's floor.
        let newFractions = math.draggingDivider(index: 0, byDelta: 1000, total: 1000)
        XCTAssertEqual(newFractions[1] * 1000, 180, accuracy: 0.001)
        XCTAssertEqual(newFractions.reduce(0, +), 1.0, accuracy: 0.0001)
    }

    func testDraggingDividerClampsAtMaxFraction() {
        let math = SplitMath(
            minPoints: [0, 0],
            maxFraction: [0.6, nil],
            fractions: [0.3, 0.7]
        )
        let newFractions = math.draggingDivider(index: 0, byDelta: 1000, total: 1000)
        XCTAssertEqual(newFractions[0], 0.6, accuracy: 0.0001)
        XCTAssertEqual(newFractions.reduce(0, +), 1.0, accuracy: 0.0001)
    }

    func testDraggingDividerOutOfRangeIndexIsANoOp() {
        let math = SplitMath(minPoints: [0, 0], maxFraction: [nil, nil], fractions: [0.5, 0.5])
        XCTAssertEqual(math.draggingDivider(index: 5, byDelta: 50, total: 1000), math.fractions)
        XCTAssertEqual(math.draggingDivider(index: -1, byDelta: 50, total: 1000), math.fractions)
    }

    func testDraggingDividerFractionsAlwaysSumToOneAcrossManySteps() {
        var math = SplitMath(
            minPoints: [180, 320, 180],
            maxFraction: [0.5, nil, 0.5],
            fractions: [0.2, 0.6, 0.2]
        )
        let deltas: [CGFloat] = [50, -300, 700, -50, 10, -900, 400]
        for (i, delta) in deltas.enumerated() {
            let dividerIndex = i % 2
            math.fractions = math.draggingDivider(index: dividerIndex, byDelta: delta, total: 1000)
            XCTAssertEqual(math.fractions.reduce(0, +), 1.0, accuracy: 0.0001)
            for fraction in math.fractions {
                XCTAssertGreaterThanOrEqual(fraction, -0.0001)
            }
        }
    }

    // MARK: - SplitFractionsCodec

    func testCodecRoundTrips() {
        let fractions: [CGFloat] = [0.2, 0.5, 0.3]
        let encoded = SplitFractionsCodec.encode(fractions)
        let decoded = SplitFractionsCodec.decode(encoded)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded!.count, fractions.count)
        for (a, b) in zip(decoded!, fractions) {
            XCTAssertEqual(a, b, accuracy: 0.0001)
        }
    }

    func testCodecDecodeEmptyOrGarbageReturnsNil() {
        XCTAssertNil(SplitFractionsCodec.decode(""))
        XCTAssertNil(SplitFractionsCodec.decode("not,numbers"))
    }
}

private func XCTAssertEqual(
    _ expression1: [CGFloat],
    _ expression2: [CGFloat],
    accuracy: CGFloat,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(expression1.count, expression2.count, "array counts differ. " + message, file: file, line: line)
    for (a, b) in zip(expression1, expression2) {
        XCTAssertEqual(a, b, accuracy: accuracy, message, file: file, line: line)
    }
}
