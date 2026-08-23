import XCTest
@testable import LibraryKit

final class LibraryKitTests: XCTestCase {
    func testAppInfoName() {
        XCTAssertEqual(AppInfo.appName, "Offload")
    }
}
