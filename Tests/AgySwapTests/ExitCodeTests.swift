import Foundation
import XCTest
@testable import AgySwapCore

final class ExitCodeTests: XCTestCase {
    private func setupTwoAccounts(_ harness: TestHarness, now: Date) throws {
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: now).exitCode, 0)
        // Switch back to alice so alice is active (gen = 3)
        XCTAssertEqual(harness.runCLI(["use", "alice"], now: now).exitCode, 0)
    }

    func testExitCode2InvalidArgumentsAndModeChecks() throws {
        let harness = try TestHarness(name: "exit2")
        defer { harness.cleanup() }

        // Test build missing --test-dir
        let noTestDir = harness.runCLI(["status"], buildMode: .testing, includeTestDirFlag: false)
        XCTAssertEqual(noTestDir.exitCode, AgySwapExitCode.invalidArguments)

        // Production build rejects --test-dir, --lock-wait, --agy-bin
        let prodTestDir = harness.runCLI(["status", "--test-dir", harness.rootDir.path], buildMode: .production, includeTestDirFlag: false)
        XCTAssertEqual(prodTestDir.exitCode, AgySwapExitCode.invalidArguments)

        let prodLockWait = harness.runCLI(["status", "--lock-wait", "1s"], buildMode: .production, includeTestDirFlag: false)
        XCTAssertEqual(prodLockWait.exitCode, AgySwapExitCode.invalidArguments)

        let prodAgyBin = harness.runCLI(["run", "--an-file", "/tmp/an", "--agy-bin", "/usr/bin/true"], buildMode: .production, includeTestDirFlag: false)
        XCTAssertEqual(prodAgyBin.exitCode, AgySwapExitCode.invalidArguments)

        let prodSaveAgyBin = harness.runCLI(["save", "alice", "--agy-bin", "/usr/bin/true"], buildMode: .production, includeTestDirFlag: false)
        XCTAssertEqual(prodSaveAgyBin.exitCode, AgySwapExitCode.invalidArguments)

        // Test build `run` missing --agy-bin
        let testMissingAgyBin = harness.runCLI(["run", "--an-file", "/tmp/an"])
        XCTAssertEqual(testMissingAgyBin.exitCode, AgySwapExitCode.invalidArguments)

        // Bad account name / bad --until / bad pool
        XCTAssertEqual(harness.runCLI(["save", "bad/name"]).exitCode, AgySwapExitCode.invalidArguments)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "1", "--until", "bad-iso"]).exitCode, AgySwapExitCode.invalidArguments)
        XCTAssertEqual(harness.runCLI(["need", "unknown-pool"]).exitCode, AgySwapExitCode.invalidArguments)
    }

    func testExitCode3LockTimeoutDoesNotDeleteSwitching() throws {
        let harness = try TestHarness(name: "exit3")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupTwoAccounts(harness, now: now)

        let store = harness.makeStore()
        let lockMgr = LockManager(stateStore: store)
        let heldLock = try lockMgr.acquireStateLock(timeout: 5.0)
        defer { heldLock.release() }

        // Put a switching marker (as if holder is mid-switch) and verify exit 3 does NOT delete it
        try store.saveSwitching(SwitchingMarker(target: "carol", startedAt: ISODateCoding.format(now), pid: getpid()))

        let res = harness.runCLI(["switch-for", "gemini", "--from-gen", "3", "--lock-wait", "150ms"], now: now)
        XCTAssertEqual(res.exitCode, AgySwapExitCode.lockTimeout)
        XCTAssertTrue(res.stderr.contains(String(getpid())))
        XCTAssertTrue(store.switchingExists())
    }

    func testExitCode4UnregisteredAgyAndAppInSaveAndSwitchFor() throws {
        let harness = try TestHarness(name: "exit4")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupTwoAccounts(harness, now: now)

        // Inject unregistered Antigravity App into <test-dir>/procs
        try harness.writeProcs([
            [
                "pid": 44444,
                "path": "/Applications/Antigravity IDE.app/Contents/MacOS/Antigravity",
                "start_time": "2026-11-19T11:50:00Z"
            ]
        ])

        let saveFail = harness.runCLI(["save", "alice"], now: now)
        XCTAssertEqual(saveFail.exitCode, AgySwapExitCode.processRunning)

        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)
        let swFail = harness.runCLI(["switch-for", "gemini", "--from-gen", "3", "--wait", "1s"], now: now)
        XCTAssertEqual(swFail.exitCode, AgySwapExitCode.processRunning)
        XCTAssertTrue(swFail.stderr.contains("44444"))
        XCTAssertTrue(swFail.stderr.contains("Antigravity IDE.app"))
        XCTAssertFalse(harness.makeStore().switchingExists())

        // Unrelated agy path in procs without matching --agy-bin must NOT count as agy in test mode
        try harness.writeProcs([
            [
                "pid": 55555,
                "path": "/opt/homebrew/bin/agy",
                "start_time": "2026-11-19T11:55:00Z"
            ]
        ])
        let saveIgnoresOther = harness.runCLI(["save", "alice", "--agy-bin", "/tmp/fake-agy"], now: now)
        XCTAssertEqual(saveIgnoresOther.exitCode, AgySwapExitCode.success)

        // Unregistered executable matching --agy-bin MUST fail with exit code 4
        try harness.writeProcs([
            [
                "pid": 55555,
                "path": "/tmp/fake-agy",
                "start_time": "2026-11-19T11:55:00Z"
            ]
        ])
        let swFailAgy = harness.runCLI(["switch-for", "gemini", "--from-gen", "4", "--wait", "1s", "--agy-bin", "/tmp/fake-agy"], now: now)
        XCTAssertEqual(swFailAgy.exitCode, AgySwapExitCode.processRunning)
        XCTAssertTrue(swFailAgy.stderr.contains("55555"))
    }

    func testExitCode5WaitTimeoutOnSpawnLockAndRegisteredProcess() throws {
        let harness = try TestHarness(name: "exit5")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupTwoAccounts(harness, now: now)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        // Case A: registered process in running/ + procs stays alive past --wait
        try harness.writeProcs([
            [
                "pid": 66666,
                "path": "/tmp/fake-agy",
                "start_time": "2026-11-19T11:59:00Z"
            ]
        ])
        XCTAssertEqual(harness.runCLI(["register", "66666"], now: now).exitCode, 0)

        let waitRegTimeout = harness.runCLI(["switch-for", "gemini", "--from-gen", "3", "--wait", "150ms"], now: now)
        XCTAssertEqual(waitRegTimeout.exitCode, AgySwapExitCode.waitTimeout)
        XCTAssertFalse(harness.makeStore().switchingExists())

        // Clean up fake running registration and procs
        XCTAssertEqual(harness.runCLI(["unregister", "66666"], now: now).exitCode, 0)
        harness.clearProcs()

        // Case B: spawn.lock held in shared mode (simulating C26 `run` hanging during launch)
        let lockMgr = LockManager(stateStore: harness.makeStore())
        let spawnShared = try lockMgr.acquireSpawnShared(timeout: 2.0, signalCheck: { nil })
        defer { spawnShared.release() }

        let waitSpawnTimeout = harness.runCLI(["switch-for", "gemini", "--from-gen", "3", "--wait", "150ms"], now: now)
        XCTAssertEqual(waitSpawnTimeout.exitCode, AgySwapExitCode.waitTimeout)
        XCTAssertFalse(harness.makeStore().switchingExists())
    }

    func testExitCode6IdentityMismatch() throws {
        let harness = try TestHarness(name: "exit6")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupTwoAccounts(harness, now: now)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        // Live matches carol instead of active alice
        let carolBackup = harness.readBackupSlot(account: "carol")!
        try harness.writeLiveSlot(carolBackup)

        let res = harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now)
        XCTAssertEqual(res.exitCode, AgySwapExitCode.identityMismatch)

        // Live matches unknown token
        try harness.writeLiveCredential(token: "tok-alien")
        let res2 = harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now)
        XCTAssertEqual(res2.exitCode, AgySwapExitCode.identityMismatch)
        XCTAssertFalse(harness.makeStore().switchingExists())
    }

    func testSingleAccountMismatchReturns6WithoutWritingStateOrSwitching() throws {
        let harness = try TestHarness(name: "exit6-single")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)

        try harness.writeLiveCredential(token: "tok-alien")
        let needRes = harness.runCLI(["need", "gemini"], now: now)
        XCTAssertEqual(needRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "mismatch 1")

        let stateBefore = try Data(contentsOf: harness.makeStore().stateFileURL)
        let swRes = harness.runCLI(["switch-for", "gemini", "--from-gen", "1"], now: now)
        XCTAssertEqual(swRes.exitCode, AgySwapExitCode.identityMismatch)
        XCTAssertFalse(harness.makeStore().switchingExists())
        XCTAssertEqual(try Data(contentsOf: harness.makeStore().stateFileURL), stateBefore)
    }

    func testExitCode7ReadbackMismatchRollsBackCleanly() throws {
        let harness = try TestHarness(name: "exit7")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupTwoAccounts(harness, now: now)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        // Modify live token metadata (keeping same refresh_token) to verify step 6 updates active backup
        let updatedLive = harness.makeCredentialData(token: "tok-alice", email: "alice-refreshed@example.com")
        try harness.writeLiveSlot(updatedLive)

        // C8: inject readback mismatch
        try harness.writeInject(InjectConfig(liveReadbackMismatch: true))

        let res = harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now)
        XCTAssertEqual(res.exitCode, AgySwapExitCode.liveWriteFailed)

        // Live slot rolled back to pre-switch live content; active backup has updatedLive; gen unchanged; journal & switching deleted
        XCTAssertEqual(harness.readLiveSlot(), updatedLive)
        XCTAssertEqual(harness.readBackupSlot(account: "alice"), updatedLive)
        let state = try harness.makeStore().loadState()
        XCTAssertEqual(state.active, "alice")
        XCTAssertEqual(state.gen, 3)
        XCTAssertFalse(harness.makeStore().switchingExists())
        XCTAssertNil(try harness.makeStore().loadJournal())
    }

    func testExitCode8BackupWriteFailureLeavesLiveUntouched() throws {
        let harness = try TestHarness(name: "exit8")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupTwoAccounts(harness, now: now)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        let beforeLive = harness.readLiveSlot()
        try harness.writeInject(InjectConfig(backupWriteFail: true))

        let res = harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now)
        XCTAssertEqual(res.exitCode, AgySwapExitCode.backupWriteFailed)
        XCTAssertEqual(harness.readLiveSlot(), beforeLive)
        XCTAssertFalse(harness.makeStore().switchingExists())
        XCTAssertNil(try harness.makeStore().loadJournal())
    }

    func testExitCode9DuplicateAccountOnSave() throws {
        let harness = try TestHarness(name: "exit9")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)

        // Try saving same refresh_token under a different name
        let dupRes = harness.runCLI(["save", "carol"], now: now)
        XCTAssertEqual(dupRes.exitCode, AgySwapExitCode.duplicateAccount)
        XCTAssertNil(harness.readBackupSlot(account: "carol"))
    }

    func testExitCode10UnknownAccount() throws {
        let harness = try TestHarness(name: "exit10")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        XCTAssertEqual(harness.runCLI(["use", "nobody"], now: now).exitCode, AgySwapExitCode.accountNotFound)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "nobody", "--gen", "0"], now: now).exitCode, AgySwapExitCode.accountNotFound)
        XCTAssertEqual(harness.runCLI(["mark-invalid", "--account", "nobody", "--gen", "0"], now: now).exitCode, AgySwapExitCode.accountNotFound)
    }

    func testExitCode11InvalidLiveOnSave() throws {
        let harness = try TestHarness(name: "exit11")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!

        // Missing live slot
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, AgySwapExitCode.invalidLiveCredential)

        // Non-JSON live slot
        try harness.writeLiveSlot(Data("not json".utf8))
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, AgySwapExitCode.invalidLiveCredential)

        // JSON missing refresh_token
        try harness.writeLiveSlot(Data("{\"access_token\":\"abc\"}".utf8))
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, AgySwapExitCode.invalidLiveCredential)
    }

    func testExitCode75And76AndSwitchSuccessAndAlreadyOk() throws {
        let harness = try TestHarness(name: "exit75-76-0")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!

        // 0 accounts -> switch-for returns 76
        XCTAssertEqual(harness.runCLI(["switch-for", "gemini", "--from-gen", "0"], now: now).exitCode, AgySwapExitCode.notEnoughAccounts)

        // 1 account -> switch-for returns 76
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["switch-for", "gemini", "--from-gen", "1"], now: now).exitCode, AgySwapExitCode.notEnoughAccounts)

        // 2 accounts, alice active and usable -> switch-for returns 0 (already-ok, gen stays 2)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: now).exitCode, 0)
        let alreadyOk = harness.runCLI(["switch-for", "gemini", "--from-gen", "2"], now: now)
        XCTAssertEqual(alreadyOk.exitCode, AgySwapExitCode.success)
        XCTAssertEqual(try harness.makeStore().loadState().gen, 2)

        // Mark carol exhausted -> switch-for switches to alice (gen becomes 3)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "carol", "--gen", "2"], now: now).exitCode, 0)
        let switched = harness.runCLI(["switch-for", "gemini", "--from-gen", "2"], now: now)
        XCTAssertEqual(switched.exitCode, AgySwapExitCode.success)
        XCTAssertEqual(try harness.makeStore().loadState().active, "alice")
        XCTAssertEqual(try harness.makeStore().loadState().gen, 3)

        // Second caller with stale from-gen=2 sees gen=3 and alice usable -> already-ok (exit 0, gen stays 3)
        let concurrentCaller = harness.runCLI(["switch-for", "gemini", "--from-gen", "2"], now: now)
        XCTAssertEqual(concurrentCaller.exitCode, AgySwapExitCode.success)
        XCTAssertEqual(try harness.makeStore().loadState().gen, 3)

        // Exhaust alice too -> switch-for returns 75, gen stays 3
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)
        let exhaustedBoth = harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now)
        XCTAssertEqual(exhaustedBoth.exitCode, AgySwapExitCode.allExhausted)
        XCTAssertEqual(try harness.makeStore().loadState().gen, 3)
    }
}
