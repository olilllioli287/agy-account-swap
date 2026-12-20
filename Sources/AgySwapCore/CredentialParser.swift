import Foundation

/// Extracts credential identity (`refresh_token`) from Keychain payloads without ever logging secret content.
public enum CredentialParser {
    private static let base64Prefix = "go-keyring-base64:"
    private static let encodedPrefix = "go-keyring-encoded:"

    /// Returns the non-empty `refresh_token` if `data` decodes to a JSON object containing
    /// `token.refresh_token` or top-level `refresh_token` (preferring `token.refresh_token`),
    /// or `nil` otherwise.
    public static func extractRefreshToken(from data: Data) -> String? {
        guard let jsonData = decodePayload(data),
              let object = try? JSONSerialization.jsonObject(with: jsonData, options: []),
              let dict = object as? [String: Any] else {
            return nil
        }

        if let tokenDict = dict["token"] as? [String: Any],
           let nestedToken = tokenDict["refresh_token"] as? String,
           !nestedToken.isEmpty {
            return nestedToken
        }

        if let topLevelToken = dict["refresh_token"] as? String,
           !topLevelToken.isEmpty {
            return topLevelToken
        }

        return nil
    }

    private static func decodePayload(_ data: Data) -> Data? {
        guard let rawString = String(data: data, encoding: .utf8) else {
            return nil
        }
        if rawString.hasPrefix(base64Prefix) {
            let encoded = String(rawString.dropFirst(base64Prefix.count))
            guard !encoded.isEmpty else {
                return nil
            }
            return Data(base64Encoded: encoded)
        }
        if rawString.hasPrefix(encodedPrefix) {
            return decodeHex(rawString.dropFirst(encodedPrefix.count))
        }
        return data
    }

    private static func decodeHex(_ hex: Substring) -> Data? {
        let bytes = Array(hex.utf8)
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 2) else {
            return nil
        }
        var result = Data()
        result.reserveCapacity(bytes.count / 2)
        var index = 0
        while index < bytes.count {
            guard let high = hexNibble(bytes[index]),
                  let low = hexNibble(bytes[index + 1]) else {
                return nil
            }
            result.append((high << 4) | low)
            index += 2
        }
        return result
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39:
            return byte - 0x30
        case 0x61...0x66:
            return byte - 0x61 + 10
        case 0x41...0x46:
            return byte - 0x41 + 10
        default:
            return nil
        }
    }

    /// Finds which saved account backup matches the given live credential data.
    /// Returns `nil` if `data` is invalid or matches no backup slot.
    public static func findMatchingAccount(
        liveData: Data?,
        accounts: [String],
        keychain: KeychainStore
    ) throws -> String? {
        guard let liveData,
              let liveToken = extractRefreshToken(from: liveData) else {
            return nil
        }
        for account in accounts {
            if let backupData = try keychain.readBackupSlot(account: account),
               let backupToken = extractRefreshToken(from: backupData),
               backupToken == liveToken {
                return account
            }
        }
        return nil
    }
}
