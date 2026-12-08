import XCTest
@testable import SpaceGuardCore

/// SpaceGuard 核心契约烟雾测试。
final class SpaceGuardCoreTests: XCTestCase {
    func testCoreModuleVersion() {
        XCTAssertEqual(SpaceGuardCoreModule.version, "0.1.0")
    }
}
