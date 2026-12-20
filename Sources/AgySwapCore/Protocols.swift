import Foundation

/// Abstraction over macOS Keychain (production) and file-backed slots (testing).
public protocol KeychainStore {
    /// Reads the live active slot (`gemini` / `antigravity`). Returns `nil` if absent.
    func readActiveSlot() throws -> Data?

    /// Updates the live active slot (`gemini` / `antigravity`; via `/usr/bin/security -i` in production).
    func writeActiveSlot(_ data: Data) throws

    /// Reads back the live active slot right after writing it for byte-for-byte verification.
    func readActiveSlotForVerification() throws -> Data?

    /// Reads back the live active slot right after a rollback write for byte-for-byte verification.
    func readActiveSlotForRollbackVerification() throws -> Data?

    /// Writes the live active slot back during step 7 or post-switch verification rollback.
    func writeActiveSlotRollback(_ data: Data) throws

    /// Reads a saved backup slot (`agy-swap` / `<account>`). Returns `nil` if absent.
    func readBackupSlot(account: String) throws -> Data?

    /// Writes or updates a saved backup slot (`agy-swap` / `<account>`).
    func writeBackupSlot(account: String, data: Data) throws

    /// Lists all saved backup account names under `agy-swap`, sorted ascending.
    func listBackupAccounts() throws -> [String]
}

public extension KeychainStore {
    func readActiveSlotForVerification() throws -> Data? {
        try readActiveSlot()
    }

    func readActiveSlotForRollbackVerification() throws -> Data? {
        try readActiveSlotForVerification()
    }

    func writeActiveSlotRollback(_ data: Data) throws {
        try writeActiveSlot(data)
    }
}

/// Abstraction over process enumeration (`libproc` in production, `<test-dir>/procs` in testing).
public protocol ProcessInspector {
    /// Lists observed processes (agy executables, Antigravity App processes, and any other tracked processes).
    func listProcesses() -> [ObservedProcess]

    /// Looks up the start time of a specific PID if it is alive in the inspected process space.
    func startTime(forPID pid: Int32) -> Date?
}

/// Clock source allowing `AGY_SWAP_TEST_NOW` injection in test builds.
public protocol Clock {
    func now() -> Date
}

/// Standard wall clock.
public struct SystemClock: Clock, Sendable {
    public init() {}
    public func now() -> Date { Date() }
}

/// Fixed or environment-injected clock for testing.
public struct FixedClock: Clock, Sendable {
    private let fixedDate: Date

    public init(date: Date) {
        self.fixedDate = date
    }

    public func now() -> Date { fixedDate }
}

/// Output sink abstraction so unit tests can capture stdout/stderr cleanly without mutating global file descriptors.
public protocol OutputSink {
    func writeStdout(_ text: String)
    func writeStderr(_ text: String)
}

/// Standard process stdout/stderr sink.
public struct StandardOutputSink: OutputSink {
    public init() {}

    public func writeStdout(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    public func writeStderr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

/// Runtime configuration provided by `main` or XCTest harness.
public struct RuntimeEnvironment {
    public var buildMode: BuildMode
    public var stateDirectory: URL
    public var keychain: KeychainStore
    public var processInspector: ProcessInspector
    public var clock: Clock
    public var agyBinaryPath: String?
    public var injectConfig: InjectConfig
    public var output: OutputSink

    public init(
        buildMode: BuildMode,
        stateDirectory: URL,
        keychain: KeychainStore,
        processInspector: ProcessInspector,
        clock: Clock,
        agyBinaryPath: String?,
        injectConfig: InjectConfig = InjectConfig(),
        output: OutputSink = StandardOutputSink()
    ) {
        self.buildMode = buildMode
        self.stateDirectory = stateDirectory
        self.keychain = keychain
        self.processInspector = processInspector
        self.clock = clock
        self.agyBinaryPath = agyBinaryPath
        self.injectConfig = injectConfig
        self.output = output
    }
}
