import Foundation
import XCTest
@testable import AgySwapCore
@testable import AgySwapTestSupport

final class KeychainStubTests: XCTestCase {
    func testRealKeychainStubWritesMarkerAndThrowsOnCreation() throws {
        let harness = try TestHarness(name: "stub")
        defer { harness.cleanup() }

        let markerURL = harness.rootDir.appendingPathComponent("real-keychain-touched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))

        XCTAssertThrowsError(try SystemKeychainStore(testDirectory: harness.rootDir)) { error in
            guard case AgySwapError.realKeychainTouchedInTestBuild = error else {
                XCTFail("Expected realKeychainTouchedInTestBuild, got \(error)")
                return
            }
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
    }
}
