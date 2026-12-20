import Foundation
import AgySwapCore

#if AGY_SWAP_TEST
/// Test-build replacement for `SystemKeychainStore`.
/// Never links or calls Security.framework; writes `<test-dir>/real-keychain-touched` and fails on creation.
public final class SystemKeychainStore: KeychainStore {
    private let markerPath: String

    public init(testDirectory: URL) throws {
        try FileManager.default.createDirectory(
            at: testDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let markerURL = testDirectory.appendingPathComponent("real-keychain-touched")
        self.markerPath = markerURL.path
        let content = "real keychain stub touched at \(ISODateCoding.formatPrecise(Date()))\n"
        try content.data(using: .utf8)?.write(to: markerURL, options: [.atomic])
        throw AgySwapError.realKeychainTouchedInTestBuild(path: markerURL.path)
    }

    public func readActiveSlot() throws -> Data? {
        throw AgySwapError.realKeychainTouchedInTestBuild(path: markerPath)
    }

    public func writeActiveSlot(_ data: Data) throws {
        throw AgySwapError.realKeychainTouchedInTestBuild(path: markerPath)
    }

    public func readBackupSlot(account: String) throws -> Data? {
        throw AgySwapError.realKeychainTouchedInTestBuild(path: markerPath)
    }

    public func writeBackupSlot(account: String, data: Data) throws {
        throw AgySwapError.realKeychainTouchedInTestBuild(path: markerPath)
    }

    public func listBackupAccounts() throws -> [String] {
        throw AgySwapError.realKeychainTouchedInTestBuild(path: markerPath)
    }
}

/// Helper to load `AGY_SWAP_TEST_NOW` in test builds.
public enum TestClockLoader {
    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Clock {
        if let raw = environment["AGY_SWAP_TEST_NOW"], !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = ISODateCoding.parse(raw) else {
                throw AgySwapError.invalidArguments("invalid AGY_SWAP_TEST_NOW ISO8601 timestamp: \(raw)")
            }
            return FixedClock(date: parsed)
        }
        return SystemClock()
    }
}
#endif
