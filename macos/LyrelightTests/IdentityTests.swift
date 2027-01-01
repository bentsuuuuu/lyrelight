import XCTest
@testable import Lyrelight

final class IdentityTests: XCTestCase {
    func testCoreProductNameCrossesUniFFI() {
        XCTAssertEqual(productName(), "Lyrelight")
        XCTAssertEqual(bundleIdPrefix(), "app.lyrelight")
    }

    func testCAbiVersionIsExported() {
        XCTAssertEqual(lyrelight_c_abi_version(), 2)
    }
}
