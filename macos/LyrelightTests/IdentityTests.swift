import LyrelightCore
import XCTest

final class IdentityTests: XCTestCase {
    func testBundleIdentifierUsesAppLyrelightPrefix() throws {
        let bundleId = try XCTUnwrap(Bundle(for: IdentityTests.self).bundleIdentifier)
        XCTAssertTrue(
            bundleId.hasPrefix("app.lyrelight"),
            "bundle id \(bundleId) should start with app.lyrelight"
        )
    }

    func testCoreProductNameCrossesUniFFI() {
        XCTAssertEqual(productName(), "Lyrelight")
        XCTAssertEqual(bundleIdPrefix(), "app.lyrelight")
    }

    func testCAbiVersionIsExported() {
        XCTAssertEqual(lyrelight_c_abi_version(), 1)
    }
}
