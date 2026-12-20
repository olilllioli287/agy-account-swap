import Foundation

/// Standard exit codes defined by spec-v7 sections 4.1, 4.7, and 7.
public enum AgySwapExitCode {
    public static let success: Int32 = 0
    public static let invalidArguments: Int32 = 2
    public static let lockTimeout: Int32 = 3
    public static let processRunning: Int32 = 4
    public static let waitTimeout: Int32 = 5
    public static let identityMismatch: Int32 = 6
    public static let liveWriteFailed: Int32 = 7
    public static let backupWriteFailed: Int32 = 8
    public static let duplicateAccount: Int32 = 9
    public static let accountNotFound: Int32 = 10
    public static let invalidLiveCredential: Int32 = 11
    public static let accountMismatch: Int32 = 12
    public static let verifyFailed: Int32 = 13
    public static let allExhausted: Int32 = 75
    public static let notEnoughAccounts: Int32 = 76
    public static let binaryNotFound: Int32 = 127
}

/// Supported quota pools.
public enum Pool: String, Codable, CaseIterable, Sendable {
    case gemini = "gemini"
    case claudeGPT = "claude-gpt"
    case argon = "argon"
}

/// Validates agy-swap account names (`[A-Za-z0-9_-]{1,32}`).
public enum AccountName {
    public static func isValid(_ value: String) -> Bool {
        guard !value.isEmpty && value.count <= 32 else {
            return false
        }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x41 && scalar.value <= 0x5A) || // A-Z
            (scalar.value >= 0x61 && scalar.value <= 0x7A) || // a-z
            (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
            scalar.value == 0x2D || // -
            scalar.value == 0x5F    // _
        }
    }
}

/// Keychain slot identifiers (hardcoded per spec 4.0 and 4.1).
public enum KeychainSlot {
    public static let activeService = "gemini"
    public static let activeAccount = "antigravity"
    public static let backupService = "agy-swap"
}

/// Build variant injected by the executable entry point.
public enum BuildMode: Equatable, Sendable {
    case production
    case testing
}

/// Tracks consecutive post-switch verification failures for an account (spec 4.12).
public struct VerifyFailureRecord: Codable, Equatable, Sendable {
    public var count: Int
    public var lastFailedAt: String

    public init(count: Int, lastFailedAt: String) {
        self.count = count
        self.lastFailedAt = lastFailedAt
    }

    enum CodingKeys: String, CodingKey {
        case count
        case lastFailedAt = "last_failed_at"
    }
}

/// Persistent state stored in `<state>/state.json`.
public struct SwapStateData: Codable, Equatable, Sendable {
    /// Spec 4.12: 2 consecutive post-switch verification failures mark an account invalid.
    public static let verifyFailureInvalidThreshold = 2

    public var active: String?
    public var gen: Int
    public var lastSwitch: String?
    public var invalidAccounts: Set<String>
    public var exhausted: [String: [String: String]]
    public var mismatch: Bool
    public var verifyFailures: [String: VerifyFailureRecord]

    public init(
        active: String? = nil,
        gen: Int = 0,
        lastSwitch: String? = nil,
        invalidAccounts: Set<String> = [],
        exhausted: [String: [String: String]] = [:],
        mismatch: Bool = false,
        verifyFailures: [String: VerifyFailureRecord] = [:]
    ) {
        self.active = active
        self.gen = gen
        self.lastSwitch = lastSwitch
        self.invalidAccounts = invalidAccounts
        self.exhausted = exhausted
        self.mismatch = mismatch
        self.verifyFailures = verifyFailures
    }

    public func verifyFailureCount(for account: String) -> Int {
        verifyFailures[account]?.count ?? 0
    }

    public func verifyFailedAt(for account: String) -> String? {
        guard let record = verifyFailures[account], record.count > 0 else {
            return nil
        }
        return record.lastFailedAt
    }

    public func isEffectivelyInvalid(_ account: String) -> Bool {
        invalidAccounts.contains(account) || verifyFailureCount(for: account) >= Self.verifyFailureInvalidThreshold
    }

    enum CodingKeys: String, CodingKey {
        case active
        case gen
        case lastSwitch = "last_switch"
        case invalidAccounts = "invalid_accounts"
        case exhausted
        case mismatch
        case verifyFailures = "verify_failures"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.active = try container.decodeIfPresent(String.self, forKey: .active)
        self.gen = try container.decodeIfPresent(Int.self, forKey: .gen) ?? 0
        self.lastSwitch = try container.decodeIfPresent(String.self, forKey: .lastSwitch)
        self.invalidAccounts = try container.decodeIfPresent(Set<String>.self, forKey: .invalidAccounts) ?? []
        self.exhausted = try container.decodeIfPresent([String: [String: String]].self, forKey: .exhausted) ?? [:]
        self.mismatch = try container.decodeIfPresent(Bool.self, forKey: .mismatch) ?? false
        self.verifyFailures = try container.decodeIfPresent([String: VerifyFailureRecord].self, forKey: .verifyFailures) ?? [:]
    }
}

/// Crash-recovery journal written before step 6 (`<state>/journal.json`).
public struct JournalEntry: Codable, Equatable, Sendable {
    public var from: String
    public var to: String
    public var gen: Int
    public var pool: String?
    public var command: String
    public var startedAt: String

    public init(
        from: String,
        to: String,
        gen: Int,
        pool: String?,
        command: String,
        startedAt: String
    ) {
        self.from = from
        self.to = to
        self.gen = gen
        self.pool = pool
        self.command = command
        self.startedAt = startedAt
    }

    enum CodingKeys: String, CodingKey {
        case from
        case to
        case gen
        case pool
        case command
        case startedAt = "started_at"
    }

    private enum FallbackCodingKeys: String, CodingKey {
        case startedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.from = try container.decode(String.self, forKey: .from)
        self.to = try container.decode(String.self, forKey: .to)
        self.gen = try container.decode(Int.self, forKey: .gen)
        self.pool = try container.decodeIfPresent(String.self, forKey: .pool)
        self.command = try container.decodeIfPresent(String.self, forKey: .command) ?? "switch-for"
        if let snake = try container.decodeIfPresent(String.self, forKey: .startedAt) {
            self.startedAt = snake
        } else {
            let fallback = try decoder.container(keyedBy: FallbackCodingKeys.self)
            self.startedAt = try fallback.decodeIfPresent(String.self, forKey: .startedAt) ?? ""
        }
    }
}

/// Advisory marker written during step 2 (`<state>/switching`).
/// Only valid when `<state>/lock` is actively held.
public struct SwitchingMarker: Codable, Equatable, Sendable {
    public var target: String
    public var startedAt: String
    public var pid: Int32

    public init(target: String, startedAt: String, pid: Int32) {
        self.target = target
        self.startedAt = startedAt
        self.pid = pid
    }

    enum CodingKeys: String, CodingKey {
        case target
        case startedAt = "started_at"
        case pid
    }
}

/// Registered running agy process record (`<state>/running/<pid>`).
public struct RunningRecord: Codable, Equatable, Sendable {
    public var pid: Int32
    public var registeredAt: String
    public var registeredAtEpoch: Double

    public init(pid: Int32, registeredAt: String, registeredAtEpoch: Double) {
        self.pid = pid
        self.registeredAt = registeredAt
        self.registeredAtEpoch = registeredAtEpoch
    }

    enum CodingKeys: String, CodingKey {
        case pid
        case registeredAt = "registered_at"
        case registeredAtEpoch = "registered_at_epoch"
    }
}

/// Account section in `status --json`.
public struct StatusAccountInfo: Codable, Equatable, Sendable {
    public var name: String
    public var invalid: Bool
    public var exhausted: [String: String]
    public var verifyFailures: Int
    public var verifyFailedAt: String?

    public init(
        name: String,
        invalid: Bool,
        exhausted: [String: String],
        verifyFailures: Int = 0,
        verifyFailedAt: String? = nil
    ) {
        self.name = name
        self.invalid = invalid
        self.exhausted = exhausted
        self.verifyFailures = verifyFailures
        self.verifyFailedAt = verifyFailedAt
    }

    enum CodingKeys: String, CodingKey {
        case name
        case invalid
        case exhausted
        case verifyFailures = "verify_failures"
        case verifyFailedAt = "verify_failed_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.invalid = try container.decode(Bool.self, forKey: .invalid)
        self.exhausted = try container.decode([String: String].self, forKey: .exhausted)
        self.verifyFailures = try container.decodeIfPresent(Int.self, forKey: .verifyFailures) ?? 0
        self.verifyFailedAt = try container.decodeIfPresent(String.self, forKey: .verifyFailedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(invalid, forKey: .invalid)
        try container.encode(exhausted, forKey: .exhausted)
        try container.encode(verifyFailures, forKey: .verifyFailures)
        if let failedAt = verifyFailedAt {
            try container.encode(failedAt, forKey: .verifyFailedAt)
        }
    }
}

/// Top-level JSON output of `status --json`.
public struct StatusReport: Codable, Equatable, Sendable {
    public var active: String?
    public var gen: Int
    public var switching: Bool
    public var liveMatches: String?
    public var lastSwitch: String?
    public var accounts: [StatusAccountInfo]
    public var recoveryPending: Bool?
    public var accountsError: Bool?

    public init(
        active: String?,
        gen: Int,
        switching: Bool,
        liveMatches: String?,
        lastSwitch: String?,
        accounts: [StatusAccountInfo],
        recoveryPending: Bool? = nil,
        accountsError: Bool? = nil
    ) {
        self.active = active
        self.gen = gen
        self.switching = switching
        self.liveMatches = liveMatches
        self.lastSwitch = lastSwitch
        self.accounts = accounts
        self.recoveryPending = recoveryPending
        self.accountsError = accountsError
    }

    enum CodingKeys: String, CodingKey {
        case active
        case gen
        case switching
        case liveMatches = "live_matches"
        case lastSwitch = "last_switch"
        case accounts
        case recoveryPending = "recovery_pending"
        case accountsError = "accounts_error"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // Encode nil fields explicitly as JSON null rather than omitting keys.
        try container.encode(active, forKey: .active)
        try container.encode(gen, forKey: .gen)
        try container.encode(switching, forKey: .switching)
        try container.encode(liveMatches, forKey: .liveMatches)
        try container.encode(lastSwitch, forKey: .lastSwitch)
        try container.encode(accounts, forKey: .accounts)
        if recoveryPending == true {
            try container.encode(true, forKey: .recoveryPending)
        }
        if accountsError == true {
            try container.encode(true, forKey: .accountsError)
        }
    }
}

/// Process information returned by `ProcessInspector`.
public struct ObservedProcess: Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case agy
        case app
        case other
    }

    public var pid: Int32
    public var path: String
    public var startTime: Date
    public var kind: Kind

    public init(pid: Int32, path: String, startTime: Date, kind: Kind) {
        self.pid = pid
        self.path = path
        self.startTime = startTime
        self.kind = kind
    }
}

/// Test failure/hang injection configuration (`<test-dir>/inject.json`).
public struct InjectConfig: Codable, Equatable, Sendable {
    public var backupWriteFail: Bool?
    public var backupListFail: Bool?
    public var liveWriteFail: Bool?
    public var liveReadFail: Bool?
    public var liveReadbackMismatch: Bool?
    public var liveRollbackFail: Bool?
    public var liveRollbackReadbackMismatch: Bool?
    public var runHangSeconds: Double?
    public var registerWaitFile: String?
    public var verifyTimeoutSeconds: Double?

    public init(
        backupWriteFail: Bool? = nil,
        backupListFail: Bool? = nil,
        liveWriteFail: Bool? = nil,
        liveReadFail: Bool? = nil,
        liveReadbackMismatch: Bool? = nil,
        liveRollbackFail: Bool? = nil,
        liveRollbackReadbackMismatch: Bool? = nil,
        runHangSeconds: Double? = nil,
        registerWaitFile: String? = nil,
        verifyTimeoutSeconds: Double? = nil
    ) {
        self.backupWriteFail = backupWriteFail
        self.backupListFail = backupListFail
        self.liveWriteFail = liveWriteFail
        self.liveReadFail = liveReadFail
        self.liveReadbackMismatch = liveReadbackMismatch
        self.liveRollbackFail = liveRollbackFail
        self.liveRollbackReadbackMismatch = liveRollbackReadbackMismatch
        self.runHangSeconds = runHangSeconds
        self.registerWaitFile = registerWaitFile
        self.verifyTimeoutSeconds = verifyTimeoutSeconds
    }

    enum CodingKeys: String, CodingKey {
        case backupWriteFail = "backup_write_fail"
        case backupListFail = "backup_list_fail"
        case liveWriteFail = "live_write_fail"
        case liveReadFail = "live_read_fail"
        case liveReadbackMismatch = "live_readback_mismatch"
        case liveRollbackFail = "live_rollback_fail"
        case liveRollbackReadbackMismatch = "live_rollback_readback_mismatch"
        case runHangSeconds = "run_hang_seconds"
        case registerWaitFile = "register_wait_file"
        case verifyTimeoutSeconds = "verify_timeout_seconds"
    }
}

/// Result of `need <pool>`.
public enum NeedDecision: Equatable, Sendable {
    case ok(account: String, gen: Int)
    case switchTo(account: String, gen: Int)
    case none(earliestOrInvalid: String)
    case unknown(gen: Int)
    case mismatch(gen: Int)

    public var cliLine: String {
        switch self {
        case .ok(let account, let gen):
            return "ok \(account) \(gen)"
        case .switchTo(let account, let gen):
            return "switch \(account) \(gen)"
        case .none(let earliestOrInvalid):
            return "none \(earliestOrInvalid)"
        case .unknown(let gen):
            return "unknown \(gen)"
        case .mismatch(let gen):
            return "mismatch \(gen)"
        }
    }
}

/// Errors thrown internally by agy-swap components. Never contains credential data.
public enum AgySwapError: Error, CustomStringConvertible {
    case invalidArguments(String)
    case keychainItemNotFound(service: String, account: String)
    case keychainFailure(status: Int32, service: String, account: String, detail: String)
    case realKeychainTouchedInTestBuild(path: String)
    case lockTimeout(lockName: String, holderPID: String?)
    case signalInterrupted(Int32)
    case ioError(String)

    public var description: String {
        switch self {
        case .invalidArguments(let msg):
            return msg
        case .keychainItemNotFound(let service, let account):
            return "keychain item not found (\(service)/\(account))"
        case .keychainFailure(let status, let service, let account, let detail):
            return "keychain error \(status) on \(service)/\(account): \(detail)"
        case .realKeychainTouchedInTestBuild(let path):
            return "real keychain touched in test build (recorded at \(path))"
        case .lockTimeout(let lockName, let holderPID):
            if let pid = holderPID, !pid.isEmpty {
                return "timed out waiting for \(lockName) (holder pid: \(pid))"
            }
            return "timed out waiting for \(lockName)"
        case .signalInterrupted(let sig):
            return "interrupted by signal \(sig)"
        case .ioError(let msg):
            return msg
        }
    }
}
