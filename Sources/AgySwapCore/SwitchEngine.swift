import Darwin
import Foundation

/// Evaluates `need <pool>` on current state and Keychain slots.
public enum NeedEvaluator {
    public static func evaluate(
        pool: Pool,
        state: SwapStateData,
        accounts: [String],
        liveMatches: String?,
        now: Date,
        priority: [String] = []
    ) -> NeedDecision {
        if accounts.isEmpty {
            return .unknown(gen: state.gen)
        }
        if state.mismatch || liveMatches == nil || (state.active != nil && liveMatches != state.active) {
            return .mismatch(gen: state.gen)
        }
        if accounts.count == 1 {
            return .unknown(gen: state.gen)
        }

        let current = state.active ?? liveMatches!
        if isAccountUsable(current, pool: pool, state: state, now: now) {
            return .ok(account: current, gen: state.gen)
        }

        let others = accounts.filter { $0 != current }
        let preferred = priority.filter { others.contains($0) }
        let candidates = preferred + others.filter { !preferred.contains($0) }
        if let target = candidates.first(where: { isAccountUsable($0, pool: pool, state: state, now: now) }) {
            return .switchTo(account: target, gen: state.gen)
        }

        // No usable account exists for this pool; find earliest future exhaustion among non-invalid accounts.
        var earliestUntil: Date?
        for account in accounts {
            if state.isEffectivelyInvalid(account) {
                continue
            }
            if let iso = state.exhausted[account]?[pool.rawValue],
               let until = ISODateCoding.parse(iso),
               until > now {
                if let existing = earliestUntil {
                    if until < existing { earliestUntil = until }
                } else {
                    earliestUntil = until
                }
            }
        }

        if let earliestUntil {
            return .none(earliestOrInvalid: ISODateCoding.format(earliestUntil))
        }
        return .none(earliestOrInvalid: "invalid")
    }

    public static func isAccountUsable(
        _ account: String,
        pool: Pool,
        state: SwapStateData,
        now: Date
    ) -> Bool {
        if state.isEffectivelyInvalid(account) {
            return false
        }
        if let iso = state.exhausted[account]?[pool.rawValue],
           let until = ISODateCoding.parse(iso),
           until > now {
            return false
        }
        return true
    }
}

/// Executes `switch-for` and `use` steps 1..9 safely under locks and journal recovery.
public final class SwitchEngine {
    public static let defaultWaitSeconds: TimeInterval = 15 * 60
    public static let defaultVerifyRetryDelaySeconds: TimeInterval = 10.0

    public enum Mode {
        case switchFor(pool: Pool, fromGen: Int)
        case use(account: String, noVerify: Bool = false)

        var commandName: String {
            switch self {
            case .switchFor: return "switch-for"
            case .use: return "use"
            }
        }

        var poolName: String? {
            switch self {
            case .switchFor(let pool, _): return pool.rawValue
            case .use: return nil
            }
        }

        var skipVerification: Bool {
            switch self {
            case .switchFor: return false
            case .use(_, let noVerify): return noVerify
            }
        }
    }

    private let env: RuntimeEnvironment
    private let stateStore: StateStore
    private let lockManager: LockManager
    private let runningRegistry: RunningRegistry

    public init(
        environment: RuntimeEnvironment,
        stateStore: StateStore,
        lockManager: LockManager,
        runningRegistry: RunningRegistry
    ) {
        self.env = environment
        self.stateStore = stateStore
        self.lockManager = lockManager
        self.runningRegistry = runningRegistry
    }

    public func execute(
        mode: Mode,
        waitTimeout: TimeInterval,
        lockTimeout: TimeInterval,
        agyBinOverride: String? = nil,
        verifyRetryDelay: TimeInterval? = nil
    ) -> Int32 {
        let lockHandle: LockHandle
        do {
            lockHandle = try lockManager.acquireStateLock(timeout: lockTimeout)
        } catch AgySwapError.lockTimeout(let lockName, let holder) {
            env.output.writeStderr("agy-swap: timed out waiting for \(lockName)\(holder.map { " (holder pid: \($0))" } ?? "")\n")
            try? stateStore.appendSwapLog(
                timestamp: env.clock.now(),
                command: mode.commandName,
                from: nil,
                to: nil,
                pool: mode.poolName,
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
            let accounts = try env.keychain.listBackupAccounts()
            let now = env.clock.now()

            let target: String
            var sourceAccount: String? = state.active
            var reswitchedFromLiveMismatch = false
            switch mode {
            case .use(let requestedAccount, _):
                guard accounts.contains(requestedAccount) else {
                    env.output.writeStderr("agy-swap: account '\(requestedAccount)' has not been saved\n")
                    try logResult(command: "use", from: state.active, to: requestedAccount, pool: nil, exitCode: AgySwapExitCode.accountNotFound, reason: "gave-up-\(AgySwapExitCode.accountNotFound)")
                    return AgySwapExitCode.accountNotFound
                }
                if state.mismatch {
                    env.output.writeStderr("agy-swap: live keychain slot mismatch requires user save before switching\n")
                    try logResult(command: "use", from: state.active, to: requestedAccount, pool: nil, exitCode: AgySwapExitCode.identityMismatch, reason: "gave-up-\(AgySwapExitCode.identityMismatch)")
                    return AgySwapExitCode.identityMismatch
                }
                if state.active == requestedAccount {
                    let liveData = (try? env.keychain.readActiveSlot()) ?? nil
                    let liveMatches: String?
                    if let liveData {
                        liveMatches = (try? CredentialParser.findMatchingAccount(
                            liveData: liveData,
                            accounts: accounts,
                            keychain: env.keychain
                        )) ?? nil
                    } else {
                        liveMatches = nil
                    }

                    if liveMatches == requestedAccount {
                        try logResult(command: "use", from: state.active, to: requestedAccount, pool: nil, exitCode: AgySwapExitCode.success, reason: "already-ok")
                        return AgySwapExitCode.success
                    } else if let actualLiveAccount = liveMatches {
                        // Recorded active matches requestedAccount, but live slot actually holds another saved backup.
                        // Execute the full switch flow (steps 2..9) from `actualLiveAccount` back to `requestedAccount`.
                        sourceAccount = actualLiveAccount
                        reswitchedFromLiveMismatch = true
                    } else {
                        env.output.writeStderr("agy-swap: 無法確認實際登入帳號\n")
                        try logResult(command: "use", from: state.active, to: requestedAccount, pool: nil, exitCode: AgySwapExitCode.success, reason: "unverified-live")
                        return AgySwapExitCode.success
                    }
                }
                target = requestedAccount

            case .switchFor(let pool, _):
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
                switch decision {
                case .ok(let activeAccount, _):
                    try logResult(command: "switch-for", from: activeAccount, to: activeAccount, pool: pool.rawValue, exitCode: AgySwapExitCode.success, reason: "already-ok")
                    return AgySwapExitCode.success
                case .none(let info):
                    env.output.writeStderr("agy-swap: no available account for \(pool.rawValue) (next: \(info))\n")
                    try logResult(command: "switch-for", from: state.active, to: nil, pool: pool.rawValue, exitCode: AgySwapExitCode.allExhausted, reason: "none")
                    return AgySwapExitCode.allExhausted
                case .unknown:
                    try logResult(command: "switch-for", from: state.active, to: nil, pool: pool.rawValue, exitCode: AgySwapExitCode.notEnoughAccounts, reason: "gave-up-\(AgySwapExitCode.notEnoughAccounts)")
                    return AgySwapExitCode.notEnoughAccounts
                case .mismatch:
                    env.output.writeStderr("agy-swap: live keychain slot does not match any saved backup\n")
                    try logResult(command: "switch-for", from: state.active, to: nil, pool: pool.rawValue, exitCode: AgySwapExitCode.identityMismatch, reason: "gave-up-\(AgySwapExitCode.identityMismatch)")
                    return AgySwapExitCode.identityMismatch
                case .switchTo(let nextAccount, _):
                    target = nextAccount
                }
            }

            // Step 2: write <state>/switching
            let waitDeadline = Date().addingTimeInterval(waitTimeout)
            let marker = SwitchingMarker(
                target: target,
                startedAt: ISODateCoding.format(env.clock.now()),
                pid: getpid()
            )
            try stateStore.saveSwitching(marker)

            var spawnLockHandle: LockHandle?
            defer {
                try? stateStore.deleteSwitching()
                spawnLockHandle?.release()
            }

            // Step 3: acquire spawn.lock exclusively within --wait deadline
            spawnLockHandle = try lockManager.acquireSpawnExclusive(until: waitDeadline)
            guard spawnLockHandle != nil else {
                env.output.writeStderr("agy-swap: timed out waiting for spawn.lock during switch\n")
                try logResult(command: mode.commandName, from: sourceAccount, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.waitTimeout, reason: "gave-up-\(AgySwapExitCode.waitTimeout)")
                return AgySwapExitCode.waitTimeout
            }

            // Step 4: wait for registered agy processes, fail immediately on unregistered agy/App
            while true {
                let activeRegistered = runningRegistry.pruneAndListActivePIDs(inspector: env.processInspector)
                let observed = env.processInspector.listProcesses()

                if let rogue = observed.first(where: { ($0.kind == .agy || $0.kind == .app) && !activeRegistered.contains($0.pid) }) {
                    env.output.writeStderr("agy-swap: unregistered agy/App process running (pid=\(rogue.pid), path=\(rogue.path))\n")
                    try logResult(command: mode.commandName, from: sourceAccount, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.processRunning, reason: "gave-up-\(AgySwapExitCode.processRunning)")
                    return AgySwapExitCode.processRunning
                }

                let anyTrackedRunning = !activeRegistered.isEmpty ||
                    observed.contains(where: { $0.kind == .agy || $0.kind == .app })
                if !anyTrackedRunning {
                    break
                }

                if Date() >= waitDeadline {
                    env.output.writeStderr("agy-swap: timed out waiting for running agy processes to finish\n")
                    try logResult(command: mode.commandName, from: sourceAccount, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.waitTimeout, reason: "gave-up-\(AgySwapExitCode.waitTimeout)")
                    return AgySwapExitCode.waitTimeout
                }
                Darwin.usleep(50_000)
            }

            // Step 5: verify live slot matches expected source account's backup refresh_token
            guard let active = sourceAccount,
                  let liveData = try env.keychain.readActiveSlot(),
                  let liveToken = CredentialParser.extractRefreshToken(from: liveData),
                  let activeBackupData = try env.keychain.readBackupSlot(account: active),
                  let activeBackupToken = CredentialParser.extractRefreshToken(from: activeBackupData),
                  liveToken == activeBackupToken else {
                env.output.writeStderr("agy-swap: active keychain slot identity mismatch\n")
                try logResult(command: mode.commandName, from: sourceAccount, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.identityMismatch, reason: "gave-up-\(AgySwapExitCode.identityMismatch)")
                return AgySwapExitCode.identityMismatch
            }

            guard let targetData = try env.keychain.readBackupSlot(account: target) else {
                env.output.writeStderr("agy-swap: target backup '\(target)' is missing\n")
                try logResult(command: mode.commandName, from: active, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.accountNotFound, reason: "gave-up-\(AgySwapExitCode.accountNotFound)")
                return AgySwapExitCode.accountNotFound
            }

            // Write journal.json before Step 6
            let journal = JournalEntry(
                from: active,
                to: target,
                gen: state.gen,
                pool: mode.poolName,
                command: mode.commandName,
                startedAt: ISODateCoding.format(env.clock.now())
            )
            try stateStore.saveJournal(journal)

            // Step 6: persist live slot back to active's backup
            do {
                try env.keychain.writeBackupSlot(account: active, data: liveData)
            } catch {
                try? stateStore.deleteJournal()
                env.output.writeStderr("agy-swap: failed to write backup slot for '\(active)': \(error)\n")
                try logResult(command: mode.commandName, from: active, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.backupWriteFailed, reason: "gave-up-\(AgySwapExitCode.backupWriteFailed)")
                return AgySwapExitCode.backupWriteFailed
            }

            // Step 7: update active slot in-place to target and verify byte-for-byte
            var liveUpdateSucceeded = false
            var liveWriteError: Error?
            do {
                try env.keychain.writeActiveSlot(targetData)
                if let readBack = try env.keychain.readActiveSlotForVerification(), readBack == targetData {
                    liveUpdateSucceeded = true
                }
            } catch {
                liveWriteError = error
                liveUpdateSucceeded = false
            }

            if !liveUpdateSucceeded {
                // Roll back active slot to pre-switch live content.
                // Keep journal.json if rollback also fails so next lock holder reconciles.
                do {
                    try env.keychain.writeActiveSlotRollback(liveData)
                    try? stateStore.deleteJournal()
                } catch {
                    env.output.writeStderr("agy-swap: failed to roll back live keychain slot; preserving journal.json (\(error))\n")
                }
                if let liveWriteError {
                    env.output.writeStderr("agy-swap: failed to update or verify live keychain slot (\(liveWriteError))\n")
                } else {
                    env.output.writeStderr("agy-swap: failed to update or verify live keychain slot\n")
                }
                try logResult(command: mode.commandName, from: active, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.liveWriteFailed, reason: "gave-up-\(AgySwapExitCode.liveWriteFailed)")
                return AgySwapExitCode.liveWriteFailed
            }

            // Step 8: commit state, delete journal, log switch
            let switchTime = env.clock.now()
            state.active = target
            state.gen += 1
            state.lastSwitch = ISODateCoding.format(switchTime)
            state.mismatch = false
            try stateStore.saveState(state)
            try stateStore.deleteJournal()
            try logResult(command: mode.commandName, from: active, to: target, pool: mode.poolName, exitCode: AgySwapExitCode.success, reason: "switched", at: switchTime)

            if mode.skipVerification {
                if reswitchedFromLiveMismatch {
                    env.output.writeStderr("記錄與實際登入不符，已重新切到 \(target)\n")
                }
                return AgySwapExitCode.success
            }

            // Spec 4.12: post-switch verification while holding `lock` and `spawn.lock` exclusively.
            let effectiveRetryDelay: TimeInterval
            let effectiveVerifyTimeout: TimeInterval
            switch env.buildMode {
            case .production:
                effectiveRetryDelay = Self.defaultVerifyRetryDelaySeconds
                effectiveVerifyTimeout = PostSwitchVerifier.defaultTimeoutSeconds
            case .testing:
                effectiveRetryDelay = verifyRetryDelay ?? Self.defaultVerifyRetryDelaySeconds
                effectiveVerifyTimeout = env.injectConfig.verifyTimeoutSeconds ?? PostSwitchVerifier.defaultTimeoutSeconds
            }

            var verifyOutcome = PostSwitchVerifier.verifyOnce(
                buildMode: env.buildMode,
                configuredPath: env.agyBinaryPath,
                overridePath: agyBinOverride,
                timeout: effectiveVerifyTimeout
            )
            if verifyOutcome == .authFailed {
                if effectiveRetryDelay > 0 {
                    Thread.sleep(forTimeInterval: effectiveRetryDelay)
                }
                verifyOutcome = PostSwitchVerifier.verifyOnce(
                    buildMode: env.buildMode,
                    configuredPath: env.agyBinaryPath,
                    overridePath: agyBinOverride,
                    timeout: effectiveVerifyTimeout
                )
            }

            switch verifyOutcome {
            case .passed:
                if state.verifyFailures[target] != nil {
                    state.verifyFailures.removeValue(forKey: target)
                    try stateStore.saveState(state)
                }
                if reswitchedFromLiveMismatch {
                    env.output.writeStderr("記錄與實際登入不符，已重新切到 \(target)\n")
                }
                return AgySwapExitCode.success

            case .indeterminate:
                if reswitchedFromLiveMismatch {
                    env.output.writeStderr("記錄與實際登入不符，已重新切到 \(target)\n")
                }
                env.output.writeStderr("agy-swap: 切換完成但無法驗證登入\n")
                return AgySwapExitCode.success

            case .authFailed:
                // Write rollback journal before modifying live slot (C47: preserved if rollback fails).
                let rollbackJournal = JournalEntry(
                    from: target,
                    to: active,
                    gen: state.gen,
                    pool: mode.poolName,
                    command: mode.commandName,
                    startedAt: ISODateCoding.format(env.clock.now())
                )
                try stateStore.saveJournal(rollbackJournal)

                var rollbackSucceeded = false
                do {
                    try env.keychain.writeActiveSlotRollback(liveData)
                    if let readBack = try env.keychain.readActiveSlotForRollbackVerification(), readBack == liveData {
                        rollbackSucceeded = true
                    }
                } catch {
                    rollbackSucceeded = false
                }

                if !rollbackSucceeded {
                    env.output.writeStderr("agy-swap: 切換後驗證失敗且回切寫入或讀回核對失敗，保留 journal.json\n")
                    try logResult(
                        command: mode.commandName,
                        from: target,
                        to: active,
                        pool: mode.poolName,
                        exitCode: AgySwapExitCode.liveWriteFailed,
                        reason: "gave-up-\(AgySwapExitCode.liveWriteFailed)"
                    )
                    return AgySwapExitCode.liveWriteFailed
                }

                let rollbackTime = env.clock.now()
                state.active = active
                state.gen += 1
                state.lastSwitch = ISODateCoding.format(rollbackTime)
                state.mismatch = false
                let newFailCount = state.verifyFailureCount(for: target) + 1
                state.verifyFailures[target] = VerifyFailureRecord(
                    count: newFailCount,
                    lastFailedAt: ISODateCoding.format(rollbackTime)
                )
                try stateStore.saveState(state)
                try stateStore.deleteJournal()
                try logResult(
                    command: mode.commandName,
                    from: target,
                    to: active,
                    pool: mode.poolName,
                    exitCode: AgySwapExitCode.verifyFailed,
                    reason: "verify-failed",
                    at: rollbackTime
                )
                env.output.writeStderr("agy-swap: 切換後驗證失敗（Authentication required），已回切 \(active)；\(target) 的登入可能失效，或鑰匙圈視窗尚未允許存取。\n")
                if newFailCount >= SwapStateData.verifyFailureInvalidThreshold {
                    env.output.writeStderr("agy-swap: \(target) 已連續 \(newFailCount) 次切換後驗證失敗，視為登入失效；請重新登入 \(target) 並執行 agy-swap save \(target)。\n")
                }
                return AgySwapExitCode.verifyFailed
            }
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
    }

    private func logResult(
        command: String,
        from: String?,
        to: String?,
        pool: String?,
        exitCode: Int32,
        reason: String,
        at time: Date? = nil
    ) throws {
        try stateStore.appendSwapLog(
            timestamp: time ?? env.clock.now(),
            command: command,
            from: from,
            to: to,
            pool: pool,
            exitCode: exitCode,
            reason: reason
        )
    }
}
