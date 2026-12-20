import Darwin
import Foundation
import AgySwapCore
import AgySwapTestSupport

let output = StandardOutputSink()
let args = Array(CommandLine.arguments.dropFirst())

let parsed: ParsedCLI
do {
    parsed = try CLIParser.parse(arguments: args, buildMode: .testing)
} catch {
    output.writeStderr("agy-swap-test: \(error)\n")
    Darwin.exit(AgySwapExitCode.invalidArguments)
}

guard let testDir = parsed.testDir, !testDir.isEmpty else {
    output.writeStderr("agy-swap-test: --test-dir is required\n")
    Darwin.exit(AgySwapExitCode.invalidArguments)
}

let clock: Clock
do {
    clock = try TestClockLoader.load()
} catch {
    output.writeStderr("agy-swap-test: \(error)\n")
    Darwin.exit(AgySwapExitCode.invalidArguments)
}

let testDirURL = URL(fileURLWithPath: testDir, isDirectory: true)
let stateDirectory = testDirURL.appendingPathComponent("state", isDirectory: true)

let fileKeychain = FileKeychainStore(
    testDirectory: testDirURL,
    injectProvider: { InjectConfigLoader.load(from: testDirURL) }
)

let keychain: KeychainStore
if let securityBin = parsed.securityBin {
    let cli = SecurityCLI(
        executablePath: securityBin,
        timeout: parsed.securityTimeout ?? SecurityCLI.defaultTimeoutSeconds,
        extraEnvironment: SecurityCLI.testForwardedEnvironment()
    )
    keychain = SecurityCLIActiveKeychainStore(
        securityCLI: cli,
        backupStore: fileKeychain,
        injectProvider: { InjectConfigLoader.load(from: testDirURL) },
        output: output
    )
} else {
    keychain = fileKeychain
}

let env = RuntimeEnvironment(
    buildMode: .testing,
    stateDirectory: stateDirectory,
    keychain: keychain,
    processInspector: FileProcessInspector(testDirectory: testDirURL, agyBinaryPath: parsed.agyBin),
    clock: clock,
    agyBinaryPath: nil,
    injectConfig: InjectConfigLoader.load(from: testDirURL),
    output: output
)

let app = AgySwapApplication(environment: env, manageSignalsAndProcessGroup: true)
Darwin.exit(app.run(parsed: parsed))
