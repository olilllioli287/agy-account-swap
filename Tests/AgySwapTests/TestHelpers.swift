import Foundation
import XCTest
@testable import AgySwapCore

final class CapturingOutputSink: OutputSink {
    private let lock = NSLock()
    private(set) var stdout = ""
    private(set) var stderr = ""

    func writeStdout(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        stdout += text
    }

    func writeStderr(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        stderr += text
    }
}

struct CLIRunResult {
    var exitCode: Int32
    var stdout: String
    var stderr: String
}

final class TestHarness {
    let rootDir: URL
    var stateDir: URL { rootDir.appendingPathComponent("state", isDirectory: true) }
    var keychainDir: URL { rootDir.appendingPathComponent("keychain", isDirectory: true) }
    var procsURL: URL { rootDir.appendingPathComponent("procs", isDirectory: false) }
    var injectURL: URL { rootDir.appendingPathComponent("inject.json", isDirectory: false) }

    init(name: String = UUID().uuidString) throws {
        self.rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-swap-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true, attributes: nil)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootDir)
    }

    func makeCredentialData(token: String, email: String = "user@example.com") -> Data {
        let obj: [String: Any] = [
            "refresh_token": token,
            "access_token": "access-\(token)",
            "email": email
        ]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
    }

    func writeLiveSlot(_ data: Data) throws {
        let dir = keychainDir.appendingPathComponent(KeychainSlot.activeService, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        try data.write(to: dir.appendingPathComponent(KeychainSlot.activeAccount))
    }

    func writeLiveCredential(token: String) throws {
        try writeLiveSlot(makeCredentialData(token: token))
    }

    func readLiveSlot() -> Data? {
        let url = keychainDir
            .appendingPathComponent(KeychainSlot.activeService, isDirectory: true)
            .appendingPathComponent(KeychainSlot.activeAccount)
        return try? Data(contentsOf: url)
    }

    func readBackupSlot(account: String) -> Data? {
        let url = keychainDir
            .appendingPathComponent(KeychainSlot.backupService, isDirectory: true)
            .appendingPathComponent(account)
        return try? Data(contentsOf: url)
    }

    func writeBackupCredential(account: String, token: String) throws {
        let dir = keychainDir.appendingPathComponent(KeychainSlot.backupService, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        try makeCredentialData(token: token).write(to: dir.appendingPathComponent(account))
    }

    func writeInject(_ inject: InjectConfig) throws {
        let data = try JSONEncoder().encode(inject)
        try data.write(to: injectURL)
    }

    func clearInject() {
        try? FileManager.default.removeItem(at: injectURL)
    }

    func writeProcs(_ entries: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted])
        try data.write(to: procsURL)
    }

    func clearProcs() {
        try? FileManager.default.removeItem(at: procsURL)
    }

    func readSwapLogLines() -> [String] {
        let url = stateDir.appendingPathComponent("swap.log")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    func makeStore() -> StateStore {
        StateStore(stateDirectory: stateDir)
    }

    func makeKeychain() -> FileKeychainStore {
        FileKeychainStore(testDirectory: rootDir, injectProvider: { [rootDir] in
            InjectConfigLoader.load(from: rootDir)
        })
    }

    func runCLI(
        _ args: [String],
        buildMode: BuildMode = .testing,
        includeTestDirFlag: Bool = true,
        now: Date = Date(),
        agyBinaryPath: String? = nil,
        securityExtraEnv: [String: String] = [:]
    ) -> CLIRunResult {
        let output = CapturingOutputSink()
        var fullArgs = args
        if includeTestDirFlag && buildMode == .testing {
            if let dashIdx = fullArgs.firstIndex(of: "--") {
                fullArgs.insert(contentsOf: ["--test-dir", rootDir.path], at: dashIdx)
            } else {
                fullArgs.append(contentsOf: ["--test-dir", rootDir.path])
            }
        }

        let parsed: ParsedCLI
        do {
            parsed = try CLIParser.parse(arguments: fullArgs, buildMode: buildMode)
        } catch {
            output.writeStderr("agy-swap: \(error)\n")
            return CLIRunResult(exitCode: AgySwapExitCode.invalidArguments, stdout: output.stdout, stderr: output.stderr)
        }

        let fileKeychain = makeKeychain()
        let keychain: KeychainStore
        if buildMode == .testing, let securityBin = parsed.securityBin {
            var mergedEnv = SecurityCLI.testForwardedEnvironment()
            for (k, v) in securityExtraEnv {
                mergedEnv[k] = v
            }
            let cli = SecurityCLI(
                executablePath: securityBin,
                timeout: parsed.securityTimeout ?? SecurityCLI.defaultTimeoutSeconds,
                extraEnvironment: mergedEnv
            )
            keychain = SecurityCLIActiveKeychainStore(
                securityCLI: cli,
                backupStore: fileKeychain,
                injectProvider: { [rootDir] in InjectConfigLoader.load(from: rootDir) },
                output: output
            )
        } else {
            keychain = fileKeychain
        }

        let env = RuntimeEnvironment(
            buildMode: buildMode,
            stateDirectory: stateDir,
            keychain: keychain,
            processInspector: FileProcessInspector(testDirectory: rootDir, agyBinaryPath: parsed.agyBin ?? agyBinaryPath),
            clock: FixedClock(date: now),
            agyBinaryPath: agyBinaryPath,
            injectConfig: InjectConfigLoader.load(from: rootDir),
            output: output
        )
        let app = AgySwapApplication(environment: env, manageSignalsAndProcessGroup: false)
        let code = app.run(parsed: parsed)
        return CLIRunResult(exitCode: code, stdout: output.stdout, stderr: output.stderr)
    }
}
