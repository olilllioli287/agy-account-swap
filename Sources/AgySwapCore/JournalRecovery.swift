import Foundation

/// Handles crash-recovery of `<state>/journal.json` and stale `<state>/switching` while `<state>/lock` is held.
public enum JournalRecovery {
    /// Result of `recoverIfJournalExists`.
    public enum RecoveryResult: Equatable, Sendable {
        case noJournal
        case lockBusy
        case recovered
        case failedKeychainIgnored
    }

    /// Spec 4.11: `status`/`need`/`run` wait up to 20s for `<state>/lock` when `journal.json` exists.
    public static let defaultRecoveryLockWaitSeconds: TimeInterval = 20.0

    /// Attempts to recover `<state>/journal.json` if present by acquiring `<state>/lock` for up to
    /// `min(20s, lockTimeout)`. If the lock cannot be acquired (active switch in progress), returns
    /// `.lockBusy` so the caller proceeds with its normal flow (spec 4.11).
    ///
    /// `ignoreKeychainErrors` is strictly for read-only display commands (`status`). Execution
    /// commands such as `run` MUST leave it `false` (fail-closed on keychain read failure).
    @discardableResult
    public static func recoverIfJournalExists(
        stateStore: StateStore,
        lockManager: LockManager,
        keychain: KeychainStore,
        clock: Clock,
        lockTimeout: TimeInterval,
        signalCheck: (() -> Int32?)? = nil,
        ignoreKeychainErrors: Bool = false
    ) throws -> RecoveryResult {
        guard stateStore.journalExists() else {
            return .noJournal
        }
        let waitLimit = min(defaultRecoveryLockWaitSeconds, lockTimeout)
        let lockHandle: LockHandle
        do {
            lockHandle = try lockManager.acquireStateLock(timeout: waitLimit, signalCheck: signalCheck)
        } catch AgySwapError.lockTimeout {
            return .lockBusy
        }
        defer { lockHandle.release() }
        do {
            _ = try recoverHoldingLock(
                stateStore: stateStore,
                keychain: keychain,
                now: clock.now()
            )
            return .recovered
        } catch AgySwapError.keychainFailure where ignoreKeychainErrors {
            return .failedKeychainIgnored
        }
    }

    /// Cleans up stale `switching` marker and reconciles `journal.json` if present.
    /// Must only be called while holding `<state>/lock`.
    public static func recoverHoldingLock(
        stateStore: StateStore,
        keychain: KeychainStore,
        now: Date
    ) throws -> SwapStateData {
        var state = try stateStore.loadState()
        let switchingMarker = stateStore.loadSwitching()
        let hadSwitching = stateStore.switchingExists()

        if let journal = try stateStore.loadJournal() {
            if hadSwitching {
                try stateStore.deleteSwitching()
            }
            try reconcileJournal(
                journal,
                state: &state,
                stateStore: stateStore,
                keychain: keychain,
                now: now
            )
            return state
        }

        if hadSwitching {
            try stateStore.deleteSwitching()
            try stateStore.appendSwapLog(
                timestamp: now,
                command: "recover",
                from: state.active,
                to: switchingMarker?.target,
                pool: nil,
                exitCode: AgySwapExitCode.success,
                reason: "stale-cleared"
            )
        }

        return state
    }

    private static func reconcileJournal(
        _ journal: JournalEntry,
        state: inout SwapStateData,
        stateStore: StateStore,
        keychain: KeychainStore,
        now: Date
    ) throws {
        let liveData = try keychain.readActiveSlot()
        let liveToken = liveData.flatMap { CredentialParser.extractRefreshToken(from: $0) }

        let toData = try keychain.readBackupSlot(account: journal.to)
        let toToken = toData.flatMap { CredentialParser.extractRefreshToken(from: $0) }

        let fromData = try keychain.readBackupSlot(account: journal.from)
        let fromToken = fromData.flatMap { CredentialParser.extractRefreshToken(from: $0) }

        let logExitCode: Int32
        if let liveToken, let toToken, liveToken == toToken {
            // Switch had already updated the live slot before crashing.
            state.active = journal.to
            state.gen = max(state.gen, journal.gen + 1)
            state.lastSwitch = ISODateCoding.format(now)
            state.mismatch = false
            logExitCode = AgySwapExitCode.success
        } else if let liveToken, let fromToken, liveToken == fromToken {
            // Live slot still holds pre-switch account.
            if state.active == nil {
                state.active = journal.from
            }
            state.mismatch = false
            logExitCode = AgySwapExitCode.success
        } else {
            // Live slot matches neither from nor to; require user `save` before future switches.
            state.mismatch = true
            logExitCode = AgySwapExitCode.identityMismatch
        }

        try stateStore.saveState(state)
        try stateStore.deleteJournal()
        try stateStore.appendSwapLog(
            timestamp: now,
            command: "recover",
            from: journal.from,
            to: journal.to,
            pool: journal.pool,
            exitCode: logExitCode,
            reason: "recovered"
        )
    }
}
