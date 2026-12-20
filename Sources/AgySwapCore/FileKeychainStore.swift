import Foundation

/// Loads `<test-dir>/inject.json` if present.
public enum InjectConfigLoader {
    public static func load(from testDirectory: URL) -> InjectConfig {
        let url = testDirectory.appendingPathComponent("inject.json")
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(InjectConfig.self, from: data) else {
            return InjectConfig()
        }
        return config
    }
}

/// File-backed Keychain implementation for test mode (`<test-dir>/keychain/<service>/<account>`).
public final class FileKeychainStore: KeychainStore {
    public let keychainRoot: URL
    private let injectProvider: () -> InjectConfig

    public init(testDirectory: URL, injectProvider: @escaping () -> InjectConfig) {
        self.keychainRoot = testDirectory.appendingPathComponent("keychain", isDirectory: true)
        self.injectProvider = injectProvider
    }

    public convenience init(testDirectory: URL, injectConfig: InjectConfig = InjectConfig()) {
        self.init(testDirectory: testDirectory, injectProvider: { injectConfig })
    }

    private func slotURL(service: String, account: String) -> URL {
        keychainRoot
            .appendingPathComponent(service, isDirectory: true)
            .appendingPathComponent(account, isDirectory: false)
    }

    public func readActiveSlot() throws -> Data? {
        if injectProvider().liveReadFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.activeService,
                account: KeychainSlot.activeAccount,
                detail: "injected live_read_fail"
            )
        }
        let url = slotURL(service: KeychainSlot.activeService, account: KeychainSlot.activeAccount)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    public func writeActiveSlot(_ data: Data) throws {
        if injectProvider().liveWriteFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.activeService,
                account: KeychainSlot.activeAccount,
                detail: "injected live_write_fail"
            )
        }
        try writeSlotFile(
            service: KeychainSlot.activeService,
            account: KeychainSlot.activeAccount,
            data: data
        )
    }

    public func readActiveSlotForVerification() throws -> Data? {
        let actual = try readActiveSlot()
        if injectProvider().liveReadbackMismatch == true {
            return Data("injected-readback-mismatch".utf8)
        }
        return actual
    }

    public func readActiveSlotForRollbackVerification() throws -> Data? {
        let actual = try readActiveSlot()
        let inject = injectProvider()
        if inject.liveReadbackMismatch == true || inject.liveRollbackReadbackMismatch == true {
            return Data("injected-rollback-readback-mismatch".utf8)
        }
        return actual
    }

    public func writeActiveSlotRollback(_ data: Data) throws {
        if injectProvider().liveRollbackFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.activeService,
                account: KeychainSlot.activeAccount,
                detail: "injected live_rollback_fail"
            )
        }
        try writeSlotFile(
            service: KeychainSlot.activeService,
            account: KeychainSlot.activeAccount,
            data: data
        )
    }

    public func readBackupSlot(account: String) throws -> Data? {
        let url = slotURL(service: KeychainSlot.backupService, account: account)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    public func writeBackupSlot(account: String, data: Data) throws {
        if injectProvider().backupWriteFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.backupService,
                account: account,
                detail: "injected backup_write_fail"
            )
        }
        try writeSlotFile(service: KeychainSlot.backupService, account: account, data: data)
    }

    public func listBackupAccounts() throws -> [String] {
        if injectProvider().backupListFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.backupService,
                account: "*",
                detail: "injected backup_list_fail"
            )
        }
        let serviceDir = keychainRoot.appendingPathComponent(KeychainSlot.backupService, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: serviceDir,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }
        var accounts: [String] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(".") { continue }
            if AccountName.isValid(name) {
                accounts.append(name)
            }
        }
        return accounts.sorted()
    }

    private func writeSlotFile(service: String, account: String, data: Data) throws {
        let url = slotURL(service: service, account: account)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        try StateStore.writeAtomically(data: data, to: url)
    }
}
