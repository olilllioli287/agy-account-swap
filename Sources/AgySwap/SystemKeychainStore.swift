import Foundation
import AgySwapCore

#if !AGY_SWAP_TEST
import Security

/// Production Keychain store.
/// Strictly touches only `gemini/antigravity` and `agy-swap/<account>`.
/// - Active slot (`gemini/antigravity`): read/written via hardcoded `/usr/bin/security` so its Keychain ACL
///   stays aligned with `agy` (which uses zalando/go-keyring via `/usr/bin/security`).
/// - Backup slots (`agy-swap/<account>`): managed directly via Security.framework.
final class SystemKeychainStore: KeychainStore {
    private static let securityBinaryPath = "/usr/bin/security"

    private let output: OutputSink
    private let securityCLI: SecurityCLI

    init(output: OutputSink = StandardOutputSink()) {
        self.output = output
        self.securityCLI = SecurityCLI(
            executablePath: Self.securityBinaryPath,
            timeout: SecurityCLI.defaultTimeoutSeconds
        )
    }

    func readActiveSlot() throws -> Data? {
        try securityCLI.readGenericPassword(
            service: KeychainSlot.activeService,
            account: KeychainSlot.activeAccount
        )
    }

    func writeActiveSlot(_ data: Data) throws {
        try securityCLI.writeActiveSlot(data, output: output)
    }

    func readBackupSlot(account: String) throws -> Data? {
        try readBackupItem(account: account)
    }

    func writeBackupSlot(account: String, data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainSlot.backupService,
            kSecAttrAccount as String: account
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return
            }
            throw makeKeychainError(status: addStatus, service: KeychainSlot.backupService, account: account)
        }

        throw makeKeychainError(status: updateStatus, service: KeychainSlot.backupService, account: account)
    }

    func listBackupAccounts() throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainSlot.backupService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw makeKeychainError(status: status, service: KeychainSlot.backupService, account: "*")
        }

        guard let items = result as? [[String: Any]] else {
            return []
        }

        var accounts: Set<String> = []
        for item in items {
            if let account = item[kSecAttrAccount as String] as? String, AccountName.isValid(account) {
                accounts.insert(account)
            }
        }
        return accounts.sorted()
    }

    private func readBackupItem(account: String) throws -> Data? {
        let service = KeychainSlot.backupService
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw makeKeychainError(status: status, service: service, account: account)
        }
        guard let data = result as? Data else {
            throw AgySwapError.keychainFailure(status: status, service: service, account: account, detail: "unexpected keychain item type")
        }
        return data
    }

    private func makeKeychainError(status: OSStatus, service: String, account: String) -> AgySwapError {
        let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return AgySwapError.keychainFailure(status: status, service: service, account: account, detail: message)
    }
}
#endif
