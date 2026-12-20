import Darwin
import Foundation

private var gAgySwapReceivedTermHup: sig_atomic_t = 0
private var gAgySwapReceivedInt: sig_atomic_t = 0
private typealias CSignalHandler = @convention(c) (Int32) -> Void

private func agySwapTermHupHandler(_ sig: Int32) {
    if gAgySwapReceivedTermHup == 0 {
        gAgySwapReceivedTermHup = sig
    }
}

private func agySwapIntHandler(_ sig: Int32) {
    gAgySwapReceivedInt = sig
}

/// Implements `agy-swap run`: optional process group isolation (skipped on `--foreground`),
/// residual `journal.json` recovery, `spawn.lock` SH coordination, `--expect-account` check,
/// `--an-file` (`live_matches` or `unknown`), fd-clean child execution, process registration,
/// and signal forwarding (ignoring `SIGINT` after spawn in `--foreground`).
public final class RunExecutor {
    public typealias WaitpidHandler = (pid_t, UnsafeMutablePointer<Int32>?, Int32) -> (pid: pid_t, err: Int32)
    public typealias RegisterHandler = (pid_t, Date) throws -> Void
    public typealias AfterSpawnLockHook = () throws -> Void

    private let env: RuntimeEnvironment
    private let stateStore: StateStore
    private let lockManager: LockManager
    private let runningRegistry: RunningRegistry
    private let manageSignalsAndProcessGroup: Bool
    private let waitpidHandler: WaitpidHandler
    private let registerHandler: RegisterHandler?
    private let afterSpawnLockHook: AfterSpawnLockHook?

    public init(
        environment: RuntimeEnvironment,
        stateStore: StateStore,
        lockManager: LockManager,
        runningRegistry: RunningRegistry,
        manageSignalsAndProcessGroup: Bool = true,
        waitpidHandler: @escaping WaitpidHandler = { pid, status, options in
            let rc = Darwin.waitpid(pid, status, options)
            return (rc, errno)
        },
        registerHandler: RegisterHandler? = nil,
        afterSpawnLockHook: AfterSpawnLockHook? = nil
    ) {
        self.env = environment
        self.stateStore = stateStore
        self.lockManager = lockManager
        self.runningRegistry = runningRegistry
        self.manageSignalsAndProcessGroup = manageSignalsAndProcessGroup
        self.waitpidHandler = waitpidHandler
        self.registerHandler = registerHandler
        self.afterSpawnLockHook = afterSpawnLockHook
    }

    public func execute(
        anFilePath: String?,
        foreground: Bool = false,
        expectAccount: String? = nil,
        agyBinOverride: String?,
        childArgs: [String],
        lockTimeout: TimeInterval
    ) -> Int32 {
        let executablePath: String
        switch resolveExecutable(override: agyBinOverride) {
        case .success(let path):
            executablePath = path
        case .failure(let error):
            env.output.writeStderr("agy-swap: \(error)\n")
            return AgySwapExitCode.binaryNotFound
        }

        var oldTerm: CSignalHandler?
        var oldInt: CSignalHandler?
        var oldHup: CSignalHandler?
        if manageSignalsAndProcessGroup {
            // Spec 4.10: `--foreground` keeps caller's foreground process group (no setpgid).
            if !foreground && Darwin.getpgrp() != Darwin.getpid() {
                _ = Darwin.setpgid(0, 0)
            }
            gAgySwapReceivedTermHup = 0
            gAgySwapReceivedInt = 0
            oldTerm = Darwin.signal(SIGTERM, agySwapTermHupHandler)
            oldHup = Darwin.signal(SIGHUP, agySwapTermHupHandler)
            // Keep SIGINT as a caught handler (never SIG_IGN) prior to spawn so:
            // 1) waiting for lock/spawn.lock aborts immediately on SIGINT, and
            // 2) child process resets SIGINT to SIG_DFL on exec instead of inheriting SIG_IGN.
            oldInt = Darwin.signal(SIGINT, agySwapIntHandler)
        }
        defer {
            if manageSignalsAndProcessGroup {
                _ = Darwin.signal(SIGTERM, oldTerm)
                _ = Darwin.signal(SIGINT, oldInt)
                _ = Darwin.signal(SIGHUP, oldHup)
            }
        }

        let runStartTime = Date()
        let recoveryWaitLimit = min(JournalRecovery.defaultRecoveryLockWaitSeconds, lockTimeout)
        let recoveryDeadline = runStartTime.addingTimeInterval(recoveryWaitLimit)

        let preLaunchSignalCheck: () -> Int32? = { [manageSignalsAndProcessGroup] in
            guard manageSignalsAndProcessGroup else { return nil }
            let th = gAgySwapReceivedTermHup
            if th != 0 { return Int32(th) }
            let intr = gAgySwapReceivedInt
            if intr != 0 { return Int32(intr) }
            return nil
        }

        // Spec 4.11: recover residual journal.json before acquiring spawn.lock (lock order: lock -> spawn.lock).
        // Fail-closed on keychain read failure: preserve journal.json and refuse to launch agy.
        do {
            _ = try JournalRecovery.recoverIfJournalExists(
                stateStore: stateStore,
                lockManager: lockManager,
                keychain: env.keychain,
                clock: env.clock,
                lockTimeout: lockTimeout,
                signalCheck: preLaunchSignalCheck,
                ignoreKeychainErrors: false
            )
        } catch AgySwapError.signalInterrupted(let sig) {
            return 128 + sig
        } catch AgySwapError.keychainFailure {
            env.output.writeStderr("agy-swap: 殘留切換紀錄無法復原（鑰匙圈讀取失敗）\n")
            return 1
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }

        let spawnHandle: LockHandle
        do {
            spawnHandle = try lockManager.acquireSpawnShared(timeout: lockTimeout, signalCheck: preLaunchSignalCheck)
        } catch AgySwapError.signalInterrupted(let sig) {
            return 128 + sig
        } catch AgySwapError.lockTimeout(let lockName, let holder) {
            env.output.writeStderr("agy-swap: timed out waiting for \(lockName)\(holder.map { " (holder pid: \($0))" } ?? "")\n")
            return AgySwapExitCode.lockTimeout
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }

        var spawnReleased = false
        defer {
            if !spawnReleased {
                spawnHandle.release()
            }
        }

        do {
            try afterSpawnLockHook?()

            // If a residual journal.json exists after acquiring spawn.lock (e.g. a SwitchEngine that
            // failed Step 7 rollback released spawn.lock before lock, or Step 1's 20s wait elapsed while
            // another command still held lock), poll-retry <state>/lock within the remaining budget
            // (<= 20s total from run start). Never fail-open while journal.json remains unrecovered.
            if stateStore.journalExists() {
                while true {
                    if let sig = preLaunchSignalCheck() {
                        return 128 + sig
                    }
                    if let staleLock = try lockManager.tryAcquireStateLockNonBlocking() {
                        defer { staleLock.release() }
                        do {
                            _ = try JournalRecovery.recoverHoldingLock(
                                stateStore: stateStore,
                                keychain: env.keychain,
                                now: env.clock.now()
                            )
                        } catch AgySwapError.keychainFailure {
                            env.output.writeStderr("agy-swap: 殘留切換紀錄無法復原（鑰匙圈讀取失敗）\n")
                            return 1
                        }
                        break
                    }
                    if !stateStore.journalExists() {
                        // Another lock holder completed recovery and deleted journal.json.
                        break
                    }
                    if Date() >= recoveryDeadline {
                        env.output.writeStderr("agy-swap: 殘留切換紀錄尚未復原且狀態鎖被占用\n")
                        return AgySwapExitCode.lockTimeout
                    }
                    Darwin.usleep(25_000)
                }
            } else if stateStore.switchingExists() {
                // Only `switching` exists without `journal.json`: try a single non-blocking cleanup.
                // Do NOT wait on <state>/lock here because a live SwitchEngine at Step 2 holds <state>/lock
                // and is waiting at Step 3 for our spawn.lock SH (waiting here would AB-BA deadlock).
                if let staleLock = try lockManager.tryAcquireStateLockNonBlocking() {
                    defer { staleLock.release() }
                    do {
                        _ = try JournalRecovery.recoverHoldingLock(
                            stateStore: stateStore,
                            keychain: env.keychain,
                            now: env.clock.now()
                        )
                    } catch AgySwapError.keychainFailure {
                        env.output.writeStderr("agy-swap: 殘留切換紀錄無法復原（鑰匙圈讀取失敗）\n")
                        return 1
                    }
                }
            }

            // Test-only hang injection inside spawn.lock critical section (C26).
            if env.buildMode == .testing,
               let hangSeconds = env.injectConfig.runHangSeconds,
               hangSeconds > 0 {
                let hangDeadline = Date().addingTimeInterval(hangSeconds)
                while Date() < hangDeadline {
                    if let sig = preLaunchSignalCheck() {
                        return 128 + sig
                    }
                    Darwin.usleep(25_000)
                }
            }

            if let sig = preLaunchSignalCheck() {
                return 128 + sig
            }

            let state = try stateStore.loadState()
            let accounts = (try? env.keychain.listBackupAccounts()) ?? []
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
            let liveLabel = liveMatches ?? "unknown"

            // Spec 4.10 / 4.11: `--expect-account` atomically checks `live_matches` under spawn.lock SH.
            if let expected = expectAccount, liveMatches != expected {
                env.output.writeStderr("現用帳號是 \(liveLabel)，不是 \(expected)\n")
                return AgySwapExitCode.accountMismatch
            }

            // Spec 4.11: `--an-file` writes `<live_matches|unknown> <gen>\n` (optional on `--foreground`).
            if let anFilePath {
                let anContent = "\(liveLabel) \(state.gen)\n"
                let anFileURL = URL(fileURLWithPath: anFilePath)
                guard let anData = anContent.data(using: .utf8) else {
                    throw AgySwapError.ioError("failed to encode an-file content")
                }
                try anData.write(to: anFileURL, options: [])
            }

            let childPID: pid_t
            do {
                childPID = try spawnChild(executablePath: executablePath, childArgs: childArgs)
            } catch {
                env.output.writeStderr("agy-swap: failed to launch \(executablePath): \(error)\n")
                return AgySwapExitCode.binaryNotFound
            }

            // Spec 4.11 / C38: ignore SIGINT in parent AFTER spawning child in `--foreground` mode
            // so the child stays in the foreground group and handles Ctrl-C itself.
            if manageSignalsAndProcessGroup && foreground {
                _ = Darwin.signal(SIGINT, SIG_IGN)
            }

            // Test-only deterministic sync point: wait for spawned child to create sentinel file before register.
            if env.buildMode == .testing,
               let waitPath = env.injectConfig.registerWaitFile,
               !waitPath.isEmpty {
                let waitDeadline = Date().addingTimeInterval(10.0)
                while !FileManager.default.fileExists(atPath: waitPath) && Date() < waitDeadline {
                    Darwin.usleep(10_000)
                }
            }

            do {
                if let customRegister = registerHandler {
                    try customRegister(childPID, env.clock.now())
                } else {
                    try runningRegistry.register(pid: childPID, at: env.clock.now())
                }
            } catch {
                _ = Darwin.kill(childPID, SIGKILL)
                reapChildBlocking(pid: childPID)
                try? runningRegistry.unregister(pid: childPID)
                env.output.writeStderr("agy-swap: 登記子程序失敗（已終止子程序 pid=\(childPID)）：\(error)\n")
                return 1
            }
            spawnHandle.release()
            spawnReleased = true

            let waitLoopSignalCheck: () -> Int32? = { [manageSignalsAndProcessGroup, foreground] in
                guard manageSignalsAndProcessGroup else { return nil }
                let th = gAgySwapReceivedTermHup
                if th != 0 { return Int32(th) }
                if !foreground {
                    let intr = gAgySwapReceivedInt
                    if intr != 0 { return Int32(intr) }
                }
                return nil
            }

            var waitStatus: Int32 = 0
            var childExited = false
            var waitFailedErrno: Int32?
            var forwardedSignal: Int32 = 0
            var killDeadline: Date?

            while !childExited {
                let (waited, waitErr) = waitpidHandler(childPID, &waitStatus, WNOHANG)
                if waited == childPID {
                    childExited = true
                    break
                } else if waited < 0 {
                    if waitErr == EINTR {
                        continue
                    }
                    waitFailedErrno = waitErr
                    childExited = true
                    break
                }

                if forwardedSignal == 0, let sig = waitLoopSignalCheck() {
                    forwardedSignal = sig
                    _ = Darwin.kill(childPID, sig)
                    killDeadline = Date().addingTimeInterval(4.0)
                } else if let deadline = killDeadline, Date() >= deadline {
                    _ = Darwin.kill(childPID, SIGKILL)
                    killDeadline = nil
                }
                Darwin.usleep(20_000)
            }

            if let waitErr = waitFailedErrno {
                // If child is still alive (or unreaped), SIGKILL and reap it before unregistering and exiting.
                let probe = Darwin.kill(childPID, 0)
                if probe == 0 || errno == EPERM {
                    _ = Darwin.kill(childPID, SIGKILL)
                    reapChildBlocking(pid: childPID)
                }
                try? runningRegistry.unregister(pid: childPID)
                env.output.writeStderr("agy-swap: waitpid 失敗（errno \(waitErr)）\n")
                if forwardedSignal != 0 {
                    return 128 + forwardedSignal
                }
                return 1
            }

            try? runningRegistry.unregister(pid: childPID)

            let low7 = waitStatus & 0x7f
            if low7 == 0 {
                // WIFEXITED
                let exitStatus = (waitStatus >> 8) & 0xff
                if forwardedSignal != 0 {
                    return exitStatus != 0 ? exitStatus : (128 + forwardedSignal)
                }
                return exitStatus
            } else if low7 != 0x7f {
                // WIFSIGNALED
                return 128 + low7
            }
            return 1
        } catch {
            env.output.writeStderr("agy-swap: \(error)\n")
            return 1
        }
    }

    private func reapChildBlocking(pid: pid_t) {
        var status: Int32 = 0
        while true {
            let reaped = Darwin.waitpid(pid, &status, 0)
            if reaped == pid {
                break
            }
            if reaped < 0 && errno == EINTR {
                continue
            }
            break
        }
    }

    /// Spawns child via `posix_spawn` WITHOUT `POSIX_SPAWN_SETPGROUP` so the child remains
    /// in `run`'s process group (new pgrp in default mode per 4.1, caller's foreground pgrp
    /// in `--foreground` mode per 4.10/C37), inheriting only stdin/stdout/stderr (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
    private func spawnChild(executablePath: String, childArgs: [String]) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw AgySwapError.ioError("posix_spawn_file_actions_init failed (errno \(errno))")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            if Darwin.fcntl(fd, F_GETFD) != -1 {
                _ = posix_spawn_file_actions_addinherit_np(&fileActions, fd)
            }
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw AgySwapError.ioError("posix_spawnattr_init failed (errno \(errno))")
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attr, flags) == 0 else {
            throw AgySwapError.ioError("posix_spawnattr_setflags failed (errno \(errno))")
        }

        let argvStrings = [executablePath] + childArgs
        var argvPtrs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argvPtrs.append(nil)
        defer {
            for ptr in argvPtrs {
                if let ptr { free(ptr) }
            }
        }

        let envStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        var envPtrs: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envPtrs.append(nil)
        defer {
            for ptr in envPtrs {
                if let ptr { free(ptr) }
            }
        }

        var childPID: pid_t = 0
        let rc = executablePath.withCString { pathPtr in
            argvPtrs.withUnsafeMutableBufferPointer { argvBuf in
                envPtrs.withUnsafeMutableBufferPointer { envBuf in
                    Darwin.posix_spawn(&childPID, pathPtr, &fileActions, &attr, argvBuf.baseAddress, envBuf.baseAddress)
                }
            }
        }
        guard rc == 0 else {
            throw AgySwapError.ioError("posix_spawn failed with errno \(rc)")
        }
        return childPID
    }

    private func resolveExecutable(override: String?) -> Result<String, AgySwapError> {
        ExecutableResolver.resolve(
            buildMode: env.buildMode,
            configuredPath: env.agyBinaryPath,
            override: override
        )
    }
}
