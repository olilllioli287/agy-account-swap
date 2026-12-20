import Foundation

/// Parsed CLI command ready for execution.
public struct ParsedCLI: Equatable {
    public enum Subcommand: Equatable {
        case status(json: Bool)
        case save(account: String)
        case use(account: String, wait: TimeInterval, noVerify: Bool = false)
        case need(pool: Pool)
        case mark(pool: Pool, account: String, gen: Int, until: Date?)
        case markInvalid(account: String, gen: Int)
        case switchFor(pool: Pool, fromGen: Int, wait: TimeInterval)
        case run(anFile: String?, foreground: Bool, expectAccount: String?, agyBin: String?, childArgs: [String])
        case register(pid: Int32)
        case unregister(pid: Int32)
    }

    public var testDir: String?
    public var lockWait: TimeInterval?
    public var agyBin: String?
    public var verifyRetryDelay: TimeInterval?
    public var securityBin: String?
    public var securityTimeout: TimeInterval?
    public var subcommand: Subcommand

    public init(
        testDir: String?,
        lockWait: TimeInterval?,
        agyBin: String? = nil,
        verifyRetryDelay: TimeInterval? = nil,
        securityBin: String? = nil,
        securityTimeout: TimeInterval? = nil,
        subcommand: Subcommand
    ) {
        self.testDir = testDir
        self.lockWait = lockWait
        self.agyBin = agyBin
        self.verifyRetryDelay = verifyRetryDelay
        self.securityBin = securityBin
        self.securityTimeout = securityTimeout
        self.subcommand = subcommand
    }
}

/// Parses and validates CLI arguments according to build mode and spec rules.
public enum CLIParser {
    public static func parse(arguments: [String], buildMode: BuildMode) throws -> ParsedCLI {
        let agySwapArgs: [String]
        let passthroughArgs: [String]
        if let dashDashIndex = arguments.firstIndex(of: "--") {
            agySwapArgs = Array(arguments[..<dashDashIndex])
            passthroughArgs = Array(arguments[(dashDashIndex + 1)...])
        } else {
            agySwapArgs = arguments
            passthroughArgs = []
        }

        // First extract global options (--test-dir, --lock-wait, --agy-bin, --verify-retry-delay,
        // --security-bin, --security-timeout) while preserving positional/subcommand tokens.
        var testDir: String?
        var lockWait: TimeInterval?
        var agyBin: String?
        var verifyRetryDelay: TimeInterval?
        var securityBin: String?
        var securityTimeout: TimeInterval?
        var remaining: [String] = []

        var i = 0
        while i < agySwapArgs.count {
            let arg = agySwapArgs[i]
            if arg == "--test-dir" {
                i += 1
                guard i < agySwapArgs.count else {
                    throw AgySwapError.invalidArguments("missing value for --test-dir")
                }
                testDir = agySwapArgs[i]
            } else if arg.hasPrefix("--test-dir=") {
                testDir = String(arg.dropFirst("--test-dir=".count))
            } else if arg == "--lock-wait" {
                i += 1
                guard i < agySwapArgs.count else {
                    throw AgySwapError.invalidArguments("missing value for --lock-wait")
                }
                guard let dur = DurationParser.parse(agySwapArgs[i]) else {
                    throw AgySwapError.invalidArguments("invalid duration for --lock-wait: \(agySwapArgs[i])")
                }
                lockWait = dur
            } else if arg.hasPrefix("--lock-wait=") {
                let val = String(arg.dropFirst("--lock-wait=".count))
                guard let dur = DurationParser.parse(val) else {
                    throw AgySwapError.invalidArguments("invalid duration for --lock-wait: \(val)")
                }
                lockWait = dur
            } else if arg == "--agy-bin" {
                i += 1
                guard i < agySwapArgs.count else {
                    throw AgySwapError.invalidArguments("missing value for --agy-bin")
                }
                agyBin = agySwapArgs[i]
            } else if arg.hasPrefix("--agy-bin=") {
                agyBin = String(arg.dropFirst("--agy-bin=".count))
            } else if arg == "--verify-retry-delay" {
                i += 1
                guard i < agySwapArgs.count else {
                    throw AgySwapError.invalidArguments("missing value for --verify-retry-delay")
                }
                guard let dur = parseVerifyRetryDelay(agySwapArgs[i]) else {
                    throw AgySwapError.invalidArguments("invalid duration for --verify-retry-delay: \(agySwapArgs[i])")
                }
                verifyRetryDelay = dur
            } else if arg.hasPrefix("--verify-retry-delay=") {
                let val = String(arg.dropFirst("--verify-retry-delay=".count))
                guard let dur = parseVerifyRetryDelay(val) else {
                    throw AgySwapError.invalidArguments("invalid duration for --verify-retry-delay: \(val)")
                }
                verifyRetryDelay = dur
            } else if arg == "--security-bin" {
                i += 1
                guard i < agySwapArgs.count else {
                    throw AgySwapError.invalidArguments("missing value for --security-bin")
                }
                securityBin = agySwapArgs[i]
            } else if arg.hasPrefix("--security-bin=") {
                securityBin = String(arg.dropFirst("--security-bin=".count))
            } else if arg == "--security-timeout" {
                i += 1
                guard i < agySwapArgs.count else {
                    throw AgySwapError.invalidArguments("missing value for --security-timeout")
                }
                guard let dur = parseSecurityTimeout(agySwapArgs[i]) else {
                    throw AgySwapError.invalidArguments("invalid duration for --security-timeout: \(agySwapArgs[i])")
                }
                securityTimeout = dur
            } else if arg.hasPrefix("--security-timeout=") {
                let val = String(arg.dropFirst("--security-timeout=".count))
                guard let dur = parseSecurityTimeout(val) else {
                    throw AgySwapError.invalidArguments("invalid duration for --security-timeout: \(val)")
                }
                securityTimeout = dur
            } else {
                remaining.append(arg)
            }
            i += 1
        }

        switch buildMode {
        case .testing:
            guard let dir = testDir, !dir.isEmpty else {
                throw AgySwapError.invalidArguments("test build requires --test-dir")
            }
            if let bin = agyBin, bin.isEmpty {
                throw AgySwapError.invalidArguments("--agy-bin cannot be empty")
            }
            if let secBin = securityBin, secBin.isEmpty {
                throw AgySwapError.invalidArguments("--security-bin cannot be empty")
            }
        case .production:
            if testDir != nil {
                throw AgySwapError.invalidArguments("production build does not accept --test-dir")
            }
            if lockWait != nil {
                throw AgySwapError.invalidArguments("production build does not accept --lock-wait")
            }
            if agyBin != nil {
                throw AgySwapError.invalidArguments("production build does not accept --agy-bin")
            }
            if verifyRetryDelay != nil {
                throw AgySwapError.invalidArguments("production build does not accept --verify-retry-delay")
            }
            if securityBin != nil {
                throw AgySwapError.invalidArguments("production build does not accept --security-bin")
            }
            if securityTimeout != nil {
                throw AgySwapError.invalidArguments("production build does not accept --security-timeout")
            }
        }

        guard let cmd = remaining.first else {
            throw AgySwapError.invalidArguments("missing subcommand")
        }
        let rest = Array(remaining.dropFirst())

        if cmd != "run" && !passthroughArgs.isEmpty {
            throw AgySwapError.invalidArguments("unexpected '--' passthrough arguments for '\(cmd)'")
        }

        let subcommand: ParsedCLI.Subcommand
        switch cmd {
        case "status":
            subcommand = try parseStatus(rest)
        case "save":
            subcommand = try parseSave(rest)
        case "use":
            subcommand = try parseUse(rest)
        case "need":
            subcommand = try parseNeed(rest)
        case "mark":
            subcommand = try parseMark(rest)
        case "mark-invalid":
            subcommand = try parseMarkInvalid(rest)
        case "switch-for":
            subcommand = try parseSwitchFor(rest)
        case "run":
            subcommand = try parseRun(rest, agyBin: agyBin, childArgs: passthroughArgs, buildMode: buildMode)
        case "register":
            subcommand = try parsePidCommand(rest, isRegister: true)
        case "unregister":
            subcommand = try parsePidCommand(rest, isRegister: false)
        default:
            throw AgySwapError.invalidArguments("unknown subcommand '\(cmd)'")
        }

        return ParsedCLI(
            testDir: testDir,
            lockWait: lockWait,
            agyBin: agyBin,
            verifyRetryDelay: verifyRetryDelay,
            securityBin: securityBin,
            securityTimeout: securityTimeout,
            subcommand: subcommand
        )
    }

    private static func parseVerifyRetryDelay(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "0" || trimmed == "0s" || trimmed == "0ms" {
            return 0
        }
        return DurationParser.parse(raw)
    }

    private static func parseSecurityTimeout(_ raw: String) -> TimeInterval? {
        if let dur = DurationParser.parse(raw) {
            return dur
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seconds = Double(trimmed), seconds.isFinite, seconds > 0 else {
            return nil
        }
        return seconds
    }

    private static func parseStatus(_ args: [String]) throws -> ParsedCLI.Subcommand {
        var json = false
        for arg in args {
            if arg == "--json" {
                json = true
            } else {
                throw AgySwapError.invalidArguments("unknown option '\(arg)' for status")
            }
        }
        return .status(json: json)
    }

    private static func parseSave(_ args: [String]) throws -> ParsedCLI.Subcommand {
        guard args.count == 1 else {
            throw AgySwapError.invalidArguments("usage: save <account>")
        }
        let account = args[0]
        guard !account.hasPrefix("-"), AccountName.isValid(account) else {
            throw AgySwapError.invalidArguments("invalid account name '\(account)'")
        }
        return .save(account: account)
    }

    private static func parseUse(_ args: [String]) throws -> ParsedCLI.Subcommand {
        var positional: [String] = []
        var wait: TimeInterval = SwitchEngine.defaultWaitSeconds
        var noVerify = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--wait" {
                i += 1
                guard i < args.count, let parsed = DurationParser.parse(args[i]) else {
                    throw AgySwapError.invalidArguments("invalid or missing value for --wait")
                }
                wait = parsed
            } else if arg.hasPrefix("--wait=") {
                let raw = String(arg.dropFirst("--wait=".count))
                guard let parsed = DurationParser.parse(raw) else {
                    throw AgySwapError.invalidArguments("invalid value for --wait: \(raw)")
                }
                wait = parsed
            } else if arg == "--no-verify" {
                noVerify = true
            } else if arg.hasPrefix("-") {
                throw AgySwapError.invalidArguments("unknown option '\(arg)' for use")
            } else {
                positional.append(arg)
            }
            i += 1
        }

        guard positional.count == 1 else {
            throw AgySwapError.invalidArguments("usage: use <account> [--wait <duration>] [--no-verify]")
        }
        let account = positional[0]
        guard AccountName.isValid(account) else {
            throw AgySwapError.invalidArguments("invalid account name '\(account)'")
        }
        return .use(account: account, wait: wait, noVerify: noVerify)
    }

    private static func parseNeed(_ args: [String]) throws -> ParsedCLI.Subcommand {
        guard args.count == 1, let pool = Pool(rawValue: args[0]) else {
            throw AgySwapError.invalidArguments("usage: need <gemini|claude-gpt|argon>")
        }
        return .need(pool: pool)
    }

    private static func parseMark(_ args: [String]) throws -> ParsedCLI.Subcommand {
        var positional: [String] = []
        var account: String?
        var gen: Int?
        var until: Date?

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--account" {
                i += 1
                guard i < args.count else {
                    throw AgySwapError.invalidArguments("missing value for --account")
                }
                account = args[i]
            } else if arg.hasPrefix("--account=") {
                account = String(arg.dropFirst("--account=".count))
            } else if arg == "--gen" {
                i += 1
                guard i < args.count, let parsed = Int(args[i]), parsed >= 0 else {
                    throw AgySwapError.invalidArguments("invalid or missing value for --gen")
                }
                gen = parsed
            } else if arg.hasPrefix("--gen=") {
                let raw = String(arg.dropFirst("--gen=".count))
                guard let parsed = Int(raw), parsed >= 0 else {
                    throw AgySwapError.invalidArguments("invalid value for --gen: \(raw)")
                }
                gen = parsed
            } else if arg == "--until" {
                i += 1
                guard i < args.count, let parsed = ISODateCoding.parse(args[i]) else {
                    throw AgySwapError.invalidArguments("invalid or missing ISO8601 value for --until")
                }
                until = parsed
            } else if arg.hasPrefix("--until=") {
                let raw = String(arg.dropFirst("--until=".count))
                guard let parsed = ISODateCoding.parse(raw) else {
                    throw AgySwapError.invalidArguments("invalid ISO8601 value for --until: \(raw)")
                }
                until = parsed
            } else if arg.hasPrefix("-") {
                throw AgySwapError.invalidArguments("unknown option '\(arg)' for mark")
            } else {
                positional.append(arg)
            }
            i += 1
        }

        guard positional.count == 1, let pool = Pool(rawValue: positional[0]) else {
            throw AgySwapError.invalidArguments("usage: mark <pool> --account <A> --gen <N> [--until <ISO>]")
        }
        guard let acct = account, AccountName.isValid(acct) else {
            throw AgySwapError.invalidArguments("missing or invalid --account")
        }
        guard let parsedGen = gen else {
            throw AgySwapError.invalidArguments("missing --gen")
        }
        return .mark(pool: pool, account: acct, gen: parsedGen, until: until)
    }

    private static func parseMarkInvalid(_ args: [String]) throws -> ParsedCLI.Subcommand {
        var account: String?
        var gen: Int?

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--account" {
                i += 1
                guard i < args.count else {
                    throw AgySwapError.invalidArguments("missing value for --account")
                }
                account = args[i]
            } else if arg.hasPrefix("--account=") {
                account = String(arg.dropFirst("--account=".count))
            } else if arg == "--gen" {
                i += 1
                guard i < args.count, let parsed = Int(args[i]), parsed >= 0 else {
                    throw AgySwapError.invalidArguments("invalid or missing value for --gen")
                }
                gen = parsed
            } else if arg.hasPrefix("--gen=") {
                let raw = String(arg.dropFirst("--gen=".count))
                guard let parsed = Int(raw), parsed >= 0 else {
                    throw AgySwapError.invalidArguments("invalid value for --gen: \(raw)")
                }
                gen = parsed
            } else {
                throw AgySwapError.invalidArguments("unknown argument '\(arg)' for mark-invalid")
            }
            i += 1
        }

        guard let acct = account, AccountName.isValid(acct) else {
            throw AgySwapError.invalidArguments("missing or invalid --account")
        }
        guard let parsedGen = gen else {
            throw AgySwapError.invalidArguments("missing --gen")
        }
        return .markInvalid(account: acct, gen: parsedGen)
    }

    private static func parseSwitchFor(_ args: [String]) throws -> ParsedCLI.Subcommand {
        var positional: [String] = []
        var fromGen: Int?
        var wait: TimeInterval = SwitchEngine.defaultWaitSeconds

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--from-gen" {
                i += 1
                guard i < args.count, let parsed = Int(args[i]), parsed >= 0 else {
                    throw AgySwapError.invalidArguments("invalid or missing value for --from-gen")
                }
                fromGen = parsed
            } else if arg.hasPrefix("--from-gen=") {
                let raw = String(arg.dropFirst("--from-gen=".count))
                guard let parsed = Int(raw), parsed >= 0 else {
                    throw AgySwapError.invalidArguments("invalid value for --from-gen: \(raw)")
                }
                fromGen = parsed
            } else if arg == "--wait" {
                i += 1
                guard i < args.count, let parsed = DurationParser.parse(args[i]) else {
                    throw AgySwapError.invalidArguments("invalid or missing value for --wait")
                }
                wait = parsed
            } else if arg.hasPrefix("--wait=") {
                let raw = String(arg.dropFirst("--wait=".count))
                guard let parsed = DurationParser.parse(raw) else {
                    throw AgySwapError.invalidArguments("invalid value for --wait: \(raw)")
                }
                wait = parsed
            } else if arg.hasPrefix("-") {
                throw AgySwapError.invalidArguments("unknown option '\(arg)' for switch-for")
            } else {
                positional.append(arg)
            }
            i += 1
        }

        guard positional.count == 1, let pool = Pool(rawValue: positional[0]) else {
            throw AgySwapError.invalidArguments("usage: switch-for <pool> --from-gen <N> [--wait <duration>]")
        }
        guard let parsedFromGen = fromGen else {
            throw AgySwapError.invalidArguments("missing --from-gen")
        }
        return .switchFor(pool: pool, fromGen: parsedFromGen, wait: wait)
    }

    private static func parseRun(
        _ args: [String],
        agyBin: String?,
        childArgs: [String],
        buildMode: BuildMode
    ) throws -> ParsedCLI.Subcommand {
        var anFile: String?
        var anFileProvided = false
        var foreground = false
        var expectAccount: String?

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--an-file" {
                i += 1
                guard i < args.count else {
                    throw AgySwapError.invalidArguments("missing value for --an-file")
                }
                anFile = args[i]
                anFileProvided = true
            } else if arg.hasPrefix("--an-file=") {
                anFile = String(arg.dropFirst("--an-file=".count))
                anFileProvided = true
            } else if arg == "--foreground" {
                foreground = true
            } else if arg == "--expect-account" {
                i += 1
                guard i < args.count else {
                    throw AgySwapError.invalidArguments("missing value for --expect-account")
                }
                expectAccount = args[i]
            } else if arg.hasPrefix("--expect-account=") {
                expectAccount = String(arg.dropFirst("--expect-account=".count))
            } else {
                throw AgySwapError.invalidArguments("unknown argument '\(arg)' for run")
            }
            i += 1
        }

        if anFileProvided {
            guard let path = anFile, !path.isEmpty else {
                throw AgySwapError.invalidArguments("--an-file cannot be empty")
            }
        } else if !foreground {
            throw AgySwapError.invalidArguments("run requires --an-file <path>")
        }

        if let expected = expectAccount {
            guard AccountName.isValid(expected) else {
                throw AgySwapError.invalidArguments("invalid account name for --expect-account: '\(expected)'")
            }
        }

        if buildMode == .testing {
            guard let bin = agyBin, !bin.isEmpty else {
                throw AgySwapError.invalidArguments("test build requires --agy-bin <path>")
            }
        }

        return .run(
            anFile: anFile,
            foreground: foreground,
            expectAccount: expectAccount,
            agyBin: agyBin,
            childArgs: childArgs
        )
    }

    private static func parsePidCommand(_ args: [String], isRegister: Bool) throws -> ParsedCLI.Subcommand {
        guard args.count == 1, let pid = Int32(args[0]), pid > 0 else {
            let name = isRegister ? "register" : "unregister"
            throw AgySwapError.invalidArguments("usage: \(name) <positive-pid>")
        }
        return isRegister ? .register(pid: pid) : .unregister(pid: pid)
    }
}

/// Executes parsed subcommands against a `RuntimeEnvironment`.
public final class AgySwapApplication {
    private let env: RuntimeEnvironment
    private let stateStore: StateStore
    private let lockManager: LockManager
    private let runningRegistry: RunningRegistry
    private let manageSignalsAndProcessGroup: Bool

    public init(environment: RuntimeEnvironment, manageSignalsAndProcessGroup: Bool = true) {
        self.env = environment
        self.stateStore = StateStore(stateDirectory: environment.stateDirectory)
        self.lockManager = LockManager(stateStore: stateStore)
        self.runningRegistry = RunningRegistry(stateStore: stateStore)
        self.manageSignalsAndProcessGroup = manageSignalsAndProcessGroup
    }

    private func effectiveEnvironment(for parsed: ParsedCLI) -> RuntimeEnvironment {
        guard env.buildMode == .testing, let overrideBin = parsed.agyBin else {
            return env
        }
        var updated = env
        updated.agyBinaryPath = overrideBin
        if let fileInspector = env.processInspector as? FileProcessInspector {
            let testDir = fileInspector.procsFileURL.deletingLastPathComponent()
            updated.processInspector = FileProcessInspector(testDirectory: testDir, agyBinaryPath: overrideBin)
        }
        return updated
    }

    public func run(parsed: ParsedCLI) -> Int32 {
        let lockTimeout = parsed.lockWait ?? LockManager.defaultLockWaitSeconds
        let effectiveEnv = effectiveEnvironment(for: parsed)

        switch parsed.subcommand {
        case .status(let json):
            return runStatus(json: json, lockTimeout: lockTimeout)
        case .save(let account):
            return runSave(account: account, lockTimeout: lockTimeout, processInspector: effectiveEnv.processInspector)
        case .use(let account, let wait, let noVerify):
            let engine = SwitchEngine(
                environment: effectiveEnv,
                stateStore: stateStore,
                lockManager: lockManager,
                runningRegistry: runningRegistry
            )
            return engine.execute(
                mode: .use(account: account, noVerify: noVerify),
                waitTimeout: wait,
                lockTimeout: lockTimeout,
                agyBinOverride: parsed.agyBin,
                verifyRetryDelay: parsed.verifyRetryDelay
            )
        case .need(let pool):
            return runNeed(pool: pool, lockTimeout: lockTimeout)
        case .mark(let pool, let account, let gen, let until):
            return runMark(pool: pool, account: account, gen: gen, until: until, lockTimeout: lockTimeout)
        case .markInvalid(let account, let gen):
            return runMarkInvalid(account: account, gen: gen, lockTimeout: lockTimeout)
        case .switchFor(let pool, let fromGen, let wait):
            let engine = SwitchEngine(
                environment: effectiveEnv,
                stateStore: stateStore,
                lockManager: lockManager,
                runningRegistry: runningRegistry
            )
            return engine.execute(
                mode: .switchFor(pool: pool, fromGen: fromGen),
                waitTimeout: wait,
                lockTimeout: lockTimeout,
                agyBinOverride: parsed.agyBin,
                verifyRetryDelay: parsed.verifyRetryDelay
            )
        case .run(let anFile, let foreground, let expectAccount, let agyBin, let childArgs):
            let executor = RunExecutor(
                environment: effectiveEnv,
                stateStore: stateStore,
                lockManager: lockManager,
                runningRegistry: runningRegistry,
                manageSignalsAndProcessGroup: manageSignalsAndProcessGroup
            )
            return executor.execute(
                anFilePath: anFile,
                foreground: foreground,
                expectAccount: expectAccount,
                agyBinOverride: agyBin,
                childArgs: childArgs,
                lockTimeout: lockTimeout
            )
        case .register(let pid):
            do {
                try runningRegistry.register(pid: pid, at: env.clock.now())
                return AgySwapExitCode.success
            } catch {
                env.output.writeStderr("agy-swap: \(error)\n")
                return 1
            }
        case .unregister(let pid):
            do {
                try runningRegistry.unregister(pid: pid)
                return AgySwapExitCode.success
            } catch {
                env.output.writeStderr("agy-swap: \(error)\n")
                return 1
            }
        }
    }

    private func runStatus(json: Bool, lockTimeout: TimeInterval) -> Int32 {
        do {
            // Spec 4.11 / C40: recover residual journal.json by waiting up to 20s for lock.
            // `status` is a read-only display command: ignore keychain failure while preserving
            // journal.json and annotating that recovery is incomplete.
            var recoveryPending = false
            let recoveryResult = try JournalRecovery.recoverIfJournalExists(
                stateStore: stateStore,
                lockManager: lockManager,
                keychain: env.keychain,
                clock: env.clock,
                lockTimeout: lockTimeout,
                ignoreKeychainErrors: true
            )
            if recoveryResult == .failedKeychainIgnored {
                recoveryPending = true
            }

            var isSwitching = false
            if stateStore.switchingExists() {
                if let staleLock = try lockManager.tryAcquireStateLockNonBlocking() {
                    defer { staleLock.release() }
                    do {
                        _ = try JournalRecovery.recoverHoldingLock(
                            stateStore: stateStore,
                            keychain: env.keychain,
                            now: env.clock.now()
                        )
                    } catch AgySwapError.keychainFailure {
                        recoveryPending = true
                    }
                    isSwitching = false
                } else {
                    isSwitching = true
                }
            }

            let now = env.clock.now()
            let rawState = try stateStore.loadState()
            let state = stateStore.prunedState(rawState, now: now)
            let accounts: [String]
            var accountsError = false
            do {
                accounts = try env.keychain.listBackupAccounts()
            } catch AgySwapError.keychainFailure {
                accounts = []
                accountsError = true
            }

            let liveMatches: String?
            if accounts.isEmpty {
                liveMatches = nil
            } else {
                let liveData = try? env.keychain.readActiveSlot()
                liveMatches = (try? CredentialParser.findMatchingAccount(
                    liveData: liveData,
                    accounts: accounts,
                    keychain: env.keychain
                )) ?? nil
            }

            let accountInfos = accounts.map { name in
                StatusAccountInfo(
                    name: name,
                    invalid: state.isEffectivelyInvalid(name),
                    exhausted: state.exhausted[name] ?? [:],
                    verifyFailures: state.verifyFailureCount(for: name),
                    verifyFailedAt: state.verifyFailedAt(for: name)
                )
            }

            let report = StatusReport(
                active: state.active,
                gen: state.gen,
                switching: isSwitching,
                liveMatches: liveMatches,
                lastSwitch: state.lastSwitch,
                accounts: accountInfos,
                recoveryPending: recoveryPending ? true : nil,
                accountsError: accountsError ? true : nil
            )

            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(report)
                if let text = String(data: data, encoding: .utf8) {
                    env.output.writeStdout(text + "\n")
                }
                if recoveryPending {
                    env.output.writeStderr("agy-swap: 警告：殘留切換紀錄復原未完成（鑰匙圈讀取失敗）\n")
                }
                if accountsError {
                    env.output.writeStderr("agy-swap: 警告：無法讀取備份帳號清單（鑰匙圈暫時不可用）\n")
                }
            } else {
                var lines: [String] = []
                lines.append("active: \(report.active ?? "(none)")")
                lines.append("gen: \(report.gen)")
                lines.append("switching: \(report.switching)")
                lines.append("live_matches: \(report.liveMatches ?? "對不上")")
                lines.append("last_switch: \(report.lastSwitch ?? "(none)")")
                if recoveryPending {
                    lines.append("recovery: 復原未完成（殘留切換紀錄無法復原：鑰匙圈讀取失敗）")
                }
                if accountsError {
                    lines.append("accounts: (讀取失敗，鑰匙圈暫時不可用)")
                } else if report.accounts.isEmpty {
                    lines.append("accounts: (none)")
                } else {
                    lines.append("accounts:")
                    for acct in report.accounts {
                        let exhaustedDesc: String
                        if acct.exhausted.isEmpty {
                            exhaustedDesc = "(none)"
                        } else {
                            exhaustedDesc = acct.exhausted.keys.sorted()
                                .map { "\($0)=\(acct.exhausted[$0]!)" }
                                .joined(separator: ", ")
                        }
                        if acct.verifyFailures > 0 {
                            let failedAtDesc = acct.verifyFailedAt.map { " (\($0))" } ?? ""
                            lines.append("  \(acct.name): invalid=\(acct.invalid), verify_failures=\(acct.verifyFailures)\(failedAtDesc), exhausted=[\(exhaustedDesc)]")
                        } else {
                            lines.append("  \(acct.name): invalid=\(acct.invalid), exhausted=[\(exhaustedDesc)]")
                        }
                    }
                }
                env.output.writeStdout(lines.joined(separator: "\n") + "\n")
            }

            return AgySwapExitCode.success
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
    }

    private func runSave(account: String, lockTimeout: TimeInterval, processInspector: ProcessInspector) -> Int32 {
        let lockHandle: LockHandle
        do {
            lockHandle = try lockManager.acquireStateLock(timeout: lockTimeout)
        } catch AgySwapError.lockTimeout(let lockName, let holder) {
            env.output.writeStderr("agy-swap: timed out waiting for \(lockName)\(holder.map { " (holder pid: \($0))" } ?? "")\n")
            try? stateStore.appendSwapLog(
                timestamp: env.clock.now(),
                command: "save",
                from: nil,
                to: account,
                pool: nil,
                exitCode: AgySwapExitCode.lockTimeout,
                reason: "gave-up-\(AgySwapExitCode.lockTimeout)"
            )
            return AgySwapExitCode.lockTimeout
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
        defer { lockHandle.release() }

        do {
            var state = try JournalRecovery.recoverHoldingLock(
                stateStore: stateStore,
                keychain: env.keychain,
                now: env.clock.now()
            )
            let now = env.clock.now()

            // Refuse immediately if any agy or Antigravity App process is running.
            let activeRegistered = runningRegistry.pruneAndListActivePIDs(inspector: processInspector)
            let observed = processInspector.listProcesses()
            if let runningProc = observed.first(where: { $0.kind == .agy || $0.kind == .app }) {
                env.output.writeStderr("agy-swap: cannot save while agy/App is running (pid=\(runningProc.pid), path=\(runningProc.path))\n")
                try stateStore.appendSwapLog(
                    timestamp: now,
                    command: "save",
                    from: state.active,
                    to: account,
                    pool: nil,
                    exitCode: AgySwapExitCode.processRunning,
                    reason: "gave-up-\(AgySwapExitCode.processRunning)"
                )
                return AgySwapExitCode.processRunning
            }
            if let regPID = activeRegistered.sorted().first {
                env.output.writeStderr("agy-swap: cannot save while registered agy process is running (pid=\(regPID))\n")
                try stateStore.appendSwapLog(
                    timestamp: now,
                    command: "save",
                    from: state.active,
                    to: account,
                    pool: nil,
                    exitCode: AgySwapExitCode.processRunning,
                    reason: "gave-up-\(AgySwapExitCode.processRunning)"
                )
                return AgySwapExitCode.processRunning
            }

            guard let liveData = try env.keychain.readActiveSlot(),
                  let liveToken = CredentialParser.extractRefreshToken(from: liveData) else {
                env.output.writeStderr("agy-swap: active keychain slot missing, invalid JSON, or missing refresh_token\n")
                try stateStore.appendSwapLog(
                    timestamp: now,
                    command: "save",
                    from: state.active,
                    to: account,
                    pool: nil,
                    exitCode: AgySwapExitCode.invalidLiveCredential,
                    reason: "gave-up-\(AgySwapExitCode.invalidLiveCredential)"
                )
                return AgySwapExitCode.invalidLiveCredential
            }

            let accounts = try env.keychain.listBackupAccounts()
            for existing in accounts where existing != account {
                if let otherData = try env.keychain.readBackupSlot(account: existing),
                   let otherToken = CredentialParser.extractRefreshToken(from: otherData),
                   otherToken == liveToken {
                    env.output.writeStderr("agy-swap: active credential is already saved under account '\(existing)'\n")
                    try stateStore.appendSwapLog(
                        timestamp: now,
                        command: "save",
                        from: state.active,
                        to: account,
                        pool: nil,
                        exitCode: AgySwapExitCode.duplicateAccount,
                        reason: "gave-up-\(AgySwapExitCode.duplicateAccount)"
                    )
                    return AgySwapExitCode.duplicateAccount
                }
            }

            try env.keychain.writeBackupSlot(account: account, data: liveData)

            let prevActive = state.active
            state.active = account
            state.gen += 1
            state.invalidAccounts.remove(account)
            state.verifyFailures.removeValue(forKey: account)
            state.mismatch = false
            try stateStore.saveState(state)

            try stateStore.appendSwapLog(
                timestamp: now,
                command: "save",
                from: prevActive,
                to: account,
                pool: nil,
                exitCode: AgySwapExitCode.success,
                reason: "saved"
            )
            return AgySwapExitCode.success
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
    }

    private func runNeed(pool: Pool, lockTimeout: TimeInterval) -> Int32 {
        do {
            // Spec 4.11: recover residual journal.json by waiting up to 20s for lock.
            try JournalRecovery.recoverIfJournalExists(
                stateStore: stateStore,
                lockManager: lockManager,
                keychain: env.keychain,
                clock: env.clock,
                lockTimeout: lockTimeout
            )

            let now = env.clock.now()
            let state = try stateStore.loadState()
            let accounts = try env.keychain.listBackupAccounts()

            let liveMatches: String?
            if state.mismatch || accounts.isEmpty {
                liveMatches = nil
            } else {
                let liveData = try env.keychain.readActiveSlot()
                liveMatches = try CredentialParser.findMatchingAccount(
                    liveData: liveData,
                    accounts: accounts,
                    keychain: env.keychain
                )
            }

            let decision = NeedEvaluator.evaluate(
                pool: pool,
                state: state,
                accounts: accounts,
                liveMatches: liveMatches,
                now: now,
                priority: stateStore.loadPriority()
            )
            env.output.writeStdout(decision.cliLine + "\n")
            return AgySwapExitCode.success
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
    }

    private func runMark(
        pool: Pool,
        account: String,
        gen: Int,
        until: Date?,
        lockTimeout: TimeInterval
    ) -> Int32 {
        let lockHandle: LockHandle
        do {
            lockHandle = try lockManager.acquireStateLock(timeout: lockTimeout)
        } catch AgySwapError.lockTimeout(let lockName, let holder) {
            env.output.writeStderr("agy-swap: timed out waiting for \(lockName)\(holder.map { " (holder pid: \($0))" } ?? "")\n")
            try? stateStore.appendSwapLog(
                timestamp: env.clock.now(),
                command: "mark",
                from: nil,
                to: account,
                pool: pool.rawValue,
                exitCode: AgySwapExitCode.lockTimeout,
                reason: "gave-up-\(AgySwapExitCode.lockTimeout)",
                extraFields: ["gen=\(gen)"]
            )
            return AgySwapExitCode.lockTimeout
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
        defer { lockHandle.release() }

        do {
            var state = try JournalRecovery.recoverHoldingLock(
                stateStore: stateStore,
                keychain: env.keychain,
                now: env.clock.now()
            )
            let now = env.clock.now()
            let accounts = try env.keychain.listBackupAccounts()
            guard accounts.contains(account) else {
                env.output.writeStderr("agy-swap: account '\(account)' has not been saved\n")
                try stateStore.appendSwapLog(
                    timestamp: now,
                    command: "mark",
                    from: state.active,
                    to: account,
                    pool: pool.rawValue,
                    exitCode: AgySwapExitCode.accountNotFound,
                    reason: "gave-up-\(AgySwapExitCode.accountNotFound)",
                    extraFields: ["gen=\(gen)"]
                )
                return AgySwapExitCode.accountNotFound
            }

            let requestedUntil = until ?? now.addingTimeInterval(3600)

            var accountPools = state.exhausted[account] ?? [:]
            let finalUntil: Date
            if let existingISO = accountPools[pool.rawValue],
               let existingDate = ISODateCoding.parse(existingISO),
               existingDate > requestedUntil {
                finalUntil = existingDate
            } else {
                finalUntil = requestedUntil
            }

            accountPools[pool.rawValue] = ISODateCoding.format(finalUntil)
            state.exhausted[account] = accountPools
            try stateStore.saveState(state)
            try stateStore.appendSwapLog(
                timestamp: now,
                command: "mark",
                from: state.active,
                to: account,
                pool: pool.rawValue,
                exitCode: AgySwapExitCode.success,
                reason: "marked",
                extraFields: ["gen=\(gen)"]
            )
            return AgySwapExitCode.success
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
    }

    private func runMarkInvalid(account: String, gen: Int, lockTimeout: TimeInterval) -> Int32 {
        let lockHandle: LockHandle
        do {
            lockHandle = try lockManager.acquireStateLock(timeout: lockTimeout)
        } catch AgySwapError.lockTimeout(let lockName, let holder) {
            env.output.writeStderr("agy-swap: timed out waiting for \(lockName)\(holder.map { " (holder pid: \($0))" } ?? "")\n")
            try? stateStore.appendSwapLog(
                timestamp: env.clock.now(),
                command: "mark-invalid",
                from: nil,
                to: account,
                pool: nil,
                exitCode: AgySwapExitCode.lockTimeout,
                reason: "gave-up-\(AgySwapExitCode.lockTimeout)",
                extraFields: ["gen=\(gen)"]
            )
            return AgySwapExitCode.lockTimeout
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
        defer { lockHandle.release() }

        do {
            var state = try JournalRecovery.recoverHoldingLock(
                stateStore: stateStore,
                keychain: env.keychain,
                now: env.clock.now()
            )
            let now = env.clock.now()
            let accounts = try env.keychain.listBackupAccounts()
            guard accounts.contains(account) else {
                env.output.writeStderr("agy-swap: account '\(account)' has not been saved\n")
                try stateStore.appendSwapLog(
                    timestamp: now,
                    command: "mark-invalid",
                    from: state.active,
                    to: account,
                    pool: nil,
                    exitCode: AgySwapExitCode.accountNotFound,
                    reason: "gave-up-\(AgySwapExitCode.accountNotFound)",
                    extraFields: ["gen=\(gen)"]
                )
                return AgySwapExitCode.accountNotFound
            }
            state.invalidAccounts.insert(account)
            try stateStore.saveState(state)
            try stateStore.appendSwapLog(
                timestamp: now,
                command: "mark-invalid",
                from: state.active,
                to: account,
                pool: nil,
                exitCode: AgySwapExitCode.success,
                reason: "marked-invalid",
                extraFields: ["gen=\(gen)"]
            )
            return AgySwapExitCode.success
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
    }
}
