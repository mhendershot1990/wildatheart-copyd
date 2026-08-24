import XCTest
@testable import CopyEngineKit

/// V2-M7: `TemplateRenderer`'s `{date}`/`{label}`/`{reel}`/`{volume}`
/// substitution and separator cleanup.
final class TemplateRendererTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14

    private func expectedDateString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: fixedDate)
    }

    func testAllTokensSubstituted() {
        let values = TemplateRenderer.Values(date: fixedDate, label: "MyLabel", reel: "A001", volume: "CARD1")
        let result = TemplateRenderer.render("{volume}/{reel}/{label}_{date}", values: values)
        XCTAssertEqual(result, "CARD1/A001/MyLabel_\(expectedDateString())")
    }

    /// The exact example from the milestone spec: a missing `reel` must not
    /// leave a leading `/` behind.
    func testMissingReelDropsLeadingSeparator() {
        let values = TemplateRenderer.Values(date: fixedDate, label: "MyLabel", reel: nil, volume: nil)
        let result = TemplateRenderer.render("{reel}/{label}", values: values)
        XCTAssertEqual(result, "MyLabel")
    }

    func testMissingLabelDropsTrailingSeparator() {
        let values = TemplateRenderer.Values(date: fixedDate, label: nil, reel: "A001", volume: nil)
        let result = TemplateRenderer.render("{reel}/{label}", values: values)
        XCTAssertEqual(result, "A001")
    }

    /// Two adjacent missing tokens must collapse to a single `/`, not `//`.
    func testTwoMissingTokensInARowCollapseDoubleSeparator() {
        let values = TemplateRenderer.Values(date: fixedDate, label: "MyLabel", reel: nil, volume: nil)
        let result = TemplateRenderer.render("{volume}/{reel}/{label}", values: values)
        XCTAssertEqual(result, "MyLabel")
    }

    /// An unrecognized token is left exactly as written, not stripped and
    /// not treated as an error.
    func testUnknownTokenLeftLiteral() {
        let values = TemplateRenderer.Values(date: fixedDate, label: "MyLabel")
        let result = TemplateRenderer.render("{unknown}/{label}", values: values)
        XCTAssertEqual(result, "{unknown}/MyLabel")
    }

    func testTemplateWithNoTokensIsUnchanged() {
        let values = TemplateRenderer.Values(date: fixedDate)
        XCTAssertEqual(TemplateRenderer.render("PlainFolder", values: values), "PlainFolder")
    }

    func testEmptyTemplateRendersEmpty() {
        let values = TemplateRenderer.Values(date: fixedDate, label: "MyLabel", reel: "A001", volume: "CARD1")
        XCTAssertEqual(TemplateRenderer.render("", values: values), "")
    }

    /// Every token missing at once must render to the empty string, not a
    /// bare run of slashes.
    func testAllTokensMissingRendersEmpty() {
        let values = TemplateRenderer.Values(date: fixedDate)
        XCTAssertEqual(TemplateRenderer.render("{volume}/{reel}/{label}", values: values), "")
    }

    func testDateTokenFormattedYYYYMMDD() {
        let values = TemplateRenderer.Values(date: fixedDate)
        XCTAssertEqual(TemplateRenderer.render("{date}", values: values), expectedDateString())
    }
}
