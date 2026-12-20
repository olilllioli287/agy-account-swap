import Darwin
import Foundation
import AgySwapCore

#if AGY_SWAP_TEST
let output = StandardOutputSink()
output.writeStderr("agy-swap: production binary was compiled with AGY_SWAP_TEST; use agy-swap-test\n")
Darwin.exit(AgySwapExitCode.invalidArguments)
#else
let output = StandardOutputSink()
let args = Array(CommandLine.arguments.dropFirst())

let parsed: ParsedCLI
do {
    parsed = try CLIParser.parse(arguments: args, buildMode: .production)
} catch {
    output.writeStderr("agy-swap: \(error)\n")
    Darwin.exit(AgySwapExitCode.invalidArguments)
}

let stateDirectory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".local/state/agy-swap", isDirectory: true)

let env = RuntimeEnvironment(
    buildMode: .production,
    stateDirectory: stateDirectory,
    keychain: SystemKeychainStore(output: output),
    processInspector: SystemProcessInspector(),
    clock: SystemClock(),
    agyBinaryPath: SystemProcessInspector.findFirstExistingAgyPath(),
    injectConfig: InjectConfig(),
    output: output
)

let app = AgySwapApplication(environment: env, manageSignalsAndProcessGroup: true)
Darwin.exit(app.run(parsed: parsed))
#endif
