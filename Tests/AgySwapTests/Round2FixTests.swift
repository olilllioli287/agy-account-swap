import Darwin
import Foundation
import XCTest
@testable import AgySwapCore

final class Round2FixTests: XCTestCase {
    private func binaryURL(named name: String) throws -> URL {
        let bundleDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        XCTFail("Built binary '\(name)' not found next to test bundle at \(bundleDir.path)")
        throw NSError(domain: "Round2FixTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing built binary \(name)"])
    }

    private func makeExecutableScript(in dir: URL, name: String, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func setupAliceAndBob(_ harness: TestHarness, now: Date) throws {
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-bob")
        XCTAssertEqual(harness.runCLI(["save", "bob"], now: now).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["use", "alice"], now: now).exitCode, 0)
        // active = alice, gen = 3, live = tok-alice
    }

    // MARK: - Task A: `use <account>` verifies live keychain slot when active == target

    func testTaskA_UseActiveEqualsTargetChecksLiveSlot() throws {
        let harness = try TestHarness(name: "r2-task-a")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T02:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()

        // Case A1: active == alice AND live == alice -> exit 0, writes nothing (gen/keychain/lastSwitch unchanged)
        let stateBeforeA1 = try store.loadState()
        let liveBeforeA1 = harness.readLiveSlot()
        let aliceBackupBeforeA1 = harness.readBackupSlot(account: "alice")
        let bobBackupBeforeA1 = harness.readBackupSlot(account: "bob")
        let switchedCountBeforeA1 = harness.readSwapLogLines().filter { $0.hasSuffix("\tswitched") }.count

        let resA1 = harness.runCLI(["use", "alice"], now: now)
        XCTAssertEqual(resA1.exitCode, 0, "stderr: \(resA1.stderr)")
        XCTAssertFalse(resA1.stderr.contains("記錄與實際登入不符"), "unexpected stderr: \(resA1.stderr)")
        XCTAssertFalse(resA1.stderr.contains("無法確認實際登入帳號"), "unexpected stderr: \(resA1.stderr)")
        XCTAssertEqual(try store.loadState(), stateBeforeA1)
        XCTAssertEqual(harness.readLiveSlot(), liveBeforeA1)
        XCTAssertEqual(harness.readBackupSlot(account: "alice"), aliceBackupBeforeA1)
        XCTAssertEqual(harness.readBackupSlot(account: "bob"), bobBackupBeforeA1)
        XCTAssertEqual(harness.readSwapLogLines().filter { $0.hasSuffix("\tswitched") }.count, switchedCountBeforeA1)

        // Case A2: active == alice BUT live actually holds refreshed bob -> full switch back to alice
        let refreshedBob = harness.makeCredentialData(token: "tok-bob", email: "bob-manual@example.com")
        try harness.writeLiveSlot(refreshedBob)

        // A2a: Must still enforce Step 4 (unregistered App running -> exit 4, does not touch keychain)
        try harness.writeProcs([
            [
                "pid": 54321,
                "path": "/Applications/Antigravity.app/Contents/MacOS/Antigravity",
                "start_time": "2026-11-22T01:55:00Z"
            ]
        ])
        let resA2Blocked = harness.runCLI(["use", "alice", "--wait", "1s"], now: now)
        XCTAssertEqual(resA2Blocked.exitCode, AgySwapExitCode.processRunning, "stderr: \(resA2Blocked.stderr)")
        XCTAssertEqual(harness.readLiveSlot(), refreshedBob)
        XCTAssertEqual(try store.loadState().gen, 3)
        harness.clearProcs()

        // A2b: No agy running -> performs full switch bob -> alice, updates bob backup, preserves alice backup
        let tSwitch = ISODateCoding.parse("2026-11-22T02:05:00Z")!
        let resA2 = harness.runCLI(["use", "alice"], now: tSwitch)
        XCTAssertEqual(resA2.exitCode, 0, "stderr: \(resA2.stderr)")
        XCTAssertTrue(
            resA2.stderr.contains("記錄與實際登入不符，已重新切到 alice"),
            "expected reswitch stderr message, got: \(resA2.stderr)"
        )
        XCTAssertEqual(harness.readLiveSlot(), aliceBackupBeforeA1, "live slot must be switched back to alice")
        XCTAssertEqual(harness.readBackupSlot(account: "alice"), aliceBackupBeforeA1, "alice backup must not be overwritten with bob")
        XCTAssertEqual(harness.readBackupSlot(account: "bob"), refreshedBob, "bob backup must preserve refreshed pre-switch live slot")
        let stateAfterA2 = try store.loadState()
        XCTAssertEqual(stateAfterA2.active, "alice")
        XCTAssertEqual(stateAfterA2.gen, 4)
        XCTAssertFalse(stateAfterA2.mismatch)
        XCTAssertFalse(store.journalExists())
        XCTAssertFalse(store.switchingExists())
        let switchedLinesAfterA2 = harness.readSwapLogLines().filter { $0.hasSuffix("\tswitched") }
        XCTAssertEqual(switchedLinesAfterA2.count, switchedCountBeforeA1 + 1)
        XCTAssertTrue(switchedLinesAfterA2.last?.contains("\tuse\tbob\talice\t-\t0\tswitched") == true, "log: \(switchedLinesAfterA2.last ?? "")")

        // Case A3a: active == alice AND live matches NO saved backup (unknown) -> exit 0, no switch, warning on stderr
        let unknownLive = harness.makeCredentialData(token: "tok-unknown-stranger")
        try harness.writeLiveSlot(unknownLive)
        let stateBeforeA3 = try store.loadState()
        let switchedCountBeforeA3 = harness.readSwapLogLines().filter { $0.hasSuffix("\tswitched") }.count

        let resA3a = harness.runCLI(["use", "alice"], now: tSwitch)
        XCTAssertEqual(resA3a.exitCode, 0, "stderr: \(resA3a.stderr)")
        XCTAssertTrue(
            resA3a.stderr.contains("無法確認實際登入帳號"),
            "expected unknown live warning, got: \(resA3a.stderr)"
        )
        XCTAssertEqual(harness.readLiveSlot(), unknownLive)
        XCTAssertEqual(try store.loadState(), stateBeforeA3)
        XCTAssertEqual(harness.readSwapLogLines().filter { $0.hasSuffix("\tswitched") }.count, switchedCountBeforeA3)

        // Case A3b: live unreadable (injected live_read_fail) -> exit 0, no switch, warning on stderr
        try harness.writeInject(InjectConfig(liveReadFail: true))
        let resA3b = harness.runCLI(["use", "alice"], now: tSwitch)
        XCTAssertEqual(resA3b.exitCode, 0, "stderr: \(resA3b.stderr)")
        XCTAssertTrue(
            resA3b.stderr.contains("無法確認實際登入帳號"),
            "expected unknown live warning on read failure, got: \(resA3b.stderr)"
        )
        XCTAssertEqual(try store.loadState(), stateBeforeA3)
        harness.clearInject()

        // Case A3c: live slot file missing (returns nil) -> exit 0, no switch, warning on stderr
        let liveSlotURL = harness.keychainDir
            .appendingPathComponent(KeychainSlot.activeService, isDirectory: true)
            .appendingPathComponent(KeychainSlot.activeAccount)
        try FileManager.default.removeItem(at: liveSlotURL)
        let resA3c = harness.runCLI(["use", "alice"], now: tSwitch)
        XCTAssertEqual(resA3c.exitCode, 0, "stderr: \(resA3c.stderr)")
        XCTAssertTrue(
            resA3c.stderr.contains("無法確認實際登入帳號"),
            "expected unknown live warning on missing live slot, got: \(resA3c.stderr)"
        )
        XCTAssertNil(harness.readLiveSlot())
        XCTAssertEqual(try store.loadState(), stateBeforeA3)
        try harness.writeLiveSlot(unknownLive)

        // Case A4: Existing identity mismatch (exit 6) paths must remain intact
        // A4a: active == alice, live == unknown, target == bob (target != active) -> exit 6
        let resA4a = harness.runCLI(["use", "bob"], now: tSwitch)
        XCTAssertEqual(resA4a.exitCode, AgySwapExitCode.identityMismatch)

        // A4b: active == alice, live == bob, target == bob (target != active) -> exit 6
        try harness.writeLiveSlot(refreshedBob)
        let resA4b = harness.runCLI(["use", "bob"], now: tSwitch)
        XCTAssertEqual(resA4b.exitCode, AgySwapExitCode.identityMismatch)

        // A4c: state.mismatch == true -> `use alice` still returns exit 6
        var mismatchedState = try store.loadState()
        mismatchedState.mismatch = true
        try store.saveState(mismatchedState)
        let resA4c = harness.runCLI(["use", "alice"], now: tSwitch)
        XCTAssertEqual(resA4c.exitCode, AgySwapExitCode.identityMismatch)
    }

    // MARK: - Task B: RunExecutor waitpid failure (< 0, errno != EINTR) must not return 0

    func testTaskB_WaitpidFailureReturnsExit1AndLogsErrno() throws {
        let harness = try TestHarness(name: "r2-task-b")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T02:00:00Z")!
        let store = harness.makeStore()
        let lockMgr = LockManager(stateStore: store)
        let registry = RunningRegistry(stateStore: store)
        let anFile = harness.rootDir.appendingPathComponent("b.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // Use injected waitpidHandler (no process-wide SIGCHLD mutation) to reap the exited child first
        // so Darwin.waitpid deterministically returns (-1, ECHILD) without leaving a zombie.
        let output = CapturingOutputSink()
        let env = RuntimeEnvironment(
            buildMode: .testing,
            stateDirectory: harness.stateDir,
            keychain: harness.makeKeychain(),
            processInspector: FileProcessInspector(testDirectory: harness.rootDir, agyBinaryPath: "/bin/sh"),
            clock: FixedClock(date: now),
            agyBinaryPath: nil,
            injectConfig: InjectConfig(),
            output: output
        )
        let executor = RunExecutor(
            environment: env,
            stateStore: store,
            lockManager: lockMgr,
            runningRegistry: registry,
            manageSignalsAndProcessGroup: false,
            waitpidHandler: { pid, status, options in
                var dummy: Int32 = 0
                while Darwin.waitpid(pid, &dummy, 0) < 0 && errno == EINTR {}
                let rc = Darwin.waitpid(pid, status, options)
                return (rc, errno)
            }
        )

        let code = executor.execute(
            anFilePath: anFile.path,
            foreground: false,
            expectAccount: nil,
            agyBinOverride: "/bin/sh",
            childArgs: ["-c", "exit 0"],
            lockTimeout: 2.0
        )

        XCTAssertEqual(code, 1, "waitpid failure must return 1, never 0 (stderr: \(output.stderr))")
        XCTAssertTrue(
            output.stderr.contains("waitpid 失敗（errno \(ECHILD)）"),
            "expected 'waitpid 失敗（errno \(ECHILD)）' on stderr, got: \(output.stderr)"
        )
        let runningEntries = (try? FileManager.default.contentsOfDirectory(atPath: store.runningDirectoryURL.path)) ?? []
        XCTAssertTrue(runningEntries.isEmpty, "running registry entry should be unregistered even after waitpid failure")
    }

    // MARK: - Task C: RunExecutor register failure must SIGKILL + waitpid child and release spawn.lock

    func testTaskC_RegisterFailureKillsReapsChildAndReleasesSpawnLock() throws {
        let harness = try TestHarness(name: "r2-task-c")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T02:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()

        // Make <state>/running/ read-only so runningRegistry.register fails with EACCES.
        let runningDir = store.runningDirectoryURL
        try FileManager.default.createDirectory(at: runningDir, withIntermediateDirectories: true, attributes: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: runningDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runningDir.path)
        }

        let pidFile = harness.rootDir.appendingPathComponent("child.pid")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "long-child.sh",
            body: "#!/bin/sh\nprintf '%s\\n' \"$$\" > \"\(pidFile.path).tmp\" && /bin/mv -f \"\(pidFile.path).tmp\" \"\(pidFile.path)\"\nexec /bin/sleep 30\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("c.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // Wait until child has written pidFile before register fails so the liveness/reap assertion is never skipped.
        try harness.writeInject(InjectConfig(registerWaitFile: pidFile.path))
        defer { harness.clearInject() }

        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let leakedPID = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               leakedPID > 0 {
                _ = Darwin.kill(leakedPID, SIGKILL)
                var st: Int32 = 0
                _ = Darwin.waitpid(leakedPID, &st, WNOHANG)
            }
        }

        let res = harness.runCLI([
            "run",
            "--an-file", anFile.path,
            "--agy-bin", fakeAgy.path,
            "--"
        ], now: now)

        XCTAssertEqual(res.exitCode, 1, "register failure must return exit 1")
        XCTAssertFalse(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "stderr should explain register failure")

        // Verify spawn.lock was released cleanly.
        let lockMgr = LockManager(stateStore: store)
        let exclusiveHandle = try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(2.0))
        XCTAssertNotNil(exclusiveHandle, "spawn.lock must be released after register failure")
        exclusiveHandle?.release()

        // Must fail (not silently skip) if pidFile was not created; confirm child is already killed and reaped (ESRCH).
        XCTAssertTrue(FileManager.default.fileExists(atPath: pidFile.path), "child pidFile must exist to verify reap")
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let childPID = try XCTUnwrap(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThan(childPID, 0)
        let alive = Darwin.kill(childPID, 0)
        let err = errno
        XCTAssertEqual(alive, -1, "child process (pid=\(childPID)) leaked alive or zombie after register failure")
        XCTAssertEqual(err, ESRCH, "expected ESRCH (reaped), got errno=\(err)")
    }

    // MARK: - Task D: `run` must fail-closed on residual journal + keychain failure; `status` remains 0 with annotation

    func testTaskD_ResidualJournalKeychainFailureBlocksRunAndAllowsStatus() throws {
        let harness = try TestHarness(name: "r2-task-d")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T02:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()

        // Plant residual journal.json and inject keychain read failure
        try store.saveJournal(JournalEntry(
            from: "alice",
            to: "bob",
            gen: 3,
            pool: "gemini",
            command: "switch-for",
            startedAt: ISODateCoding.format(now)
        ))
        try harness.writeInject(InjectConfig(liveReadFail: true))

        let ranMarker = harness.rootDir.appendingPathComponent("fake-agy-ran")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy.sh",
            body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("d.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // D1: `run` step 1 (before spawn.lock) sees residual journal + keychain failure -> exit 1, no spawn, journal preserved
        let runRes1 = harness.runCLI([
            "run",
            "--an-file", anFile.path,
            "--agy-bin", fakeAgy.path,
            "--"
        ], now: now)
        XCTAssertEqual(runRes1.exitCode, 1, "run must fail-closed (exit 1) when residual journal recovery fails keychain read; stderr: \(runRes1.stderr)")
        XCTAssertTrue(
            runRes1.stderr.contains("殘留切換紀錄無法復原（鑰匙圈讀取失敗）"),
            "expected recovery failure message on stderr, got: \(runRes1.stderr)"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path), "fake agy must NOT be spawned")
        XCTAssertTrue(store.journalExists(), "journal.json must be preserved")

        // D2: `run` step 3 (after acquiring spawn.lock) sees residual journal + keychain failure -> exit 1, no spawn, journal preserved
        // Deterministically inject residual journal.json right after spawn.lock is acquired (no wall-clock race).
        do {
            try store.deleteJournal()
            XCTAssertFalse(store.journalExists(), "journal must not exist prior to step 1")

            let d2Output = CapturingOutputSink()
            let d2Env = RuntimeEnvironment(
                buildMode: .testing,
                stateDirectory: harness.stateDir,
                keychain: harness.makeKeychain(),
                processInspector: FileProcessInspector(testDirectory: harness.rootDir, agyBinaryPath: fakeAgy.path),
                clock: FixedClock(date: now),
                agyBinaryPath: nil,
                injectConfig: InjectConfigLoader.load(from: harness.rootDir),
                output: d2Output
            )
            var hookInvoked = false
            let d2Executor = RunExecutor(
                environment: d2Env,
                stateStore: store,
                lockManager: LockManager(stateStore: store),
                runningRegistry: RunningRegistry(stateStore: store),
                manageSignalsAndProcessGroup: false,
                afterSpawnLockHook: {
                    hookInvoked = true
                    try store.saveJournal(JournalEntry(
                        from: "alice",
                        to: "bob",
                        gen: 3,
                        pool: "gemini",
                        command: "switch-for",
                        startedAt: ISODateCoding.format(now)
                    ))
                }
            )
            let d2Code = d2Executor.execute(
                anFilePath: anFile.path,
                foreground: false,
                expectAccount: nil,
                agyBinOverride: fakeAgy.path,
                childArgs: [],
                lockTimeout: 2.0
            )
            XCTAssertTrue(hookInvoked, "step 3 hook must have executed after spawn.lock acquisition")
            XCTAssertEqual(d2Code, 1, "step 3 recovery keychain failure must fail-closed (exit 1); stderr: \(d2Output.stderr)")
            XCTAssertTrue(
                d2Output.stderr.contains("殘留切換紀錄無法復原（鑰匙圈讀取失敗）"),
                "expected recovery failure message on stderr at step 3, got: \(d2Output.stderr)"
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path), "fake agy must NOT be spawned at step 3")
            XCTAssertTrue(store.journalExists(), "journal.json must remain preserved at step 3")
        }

        // D3: `status` (human-readable) still exits 0, preserves journal, and annotates recovery pending
        let statusText = harness.runCLI(["status"], now: now)
        XCTAssertEqual(statusText.exitCode, 0, "status must remain exit 0; stderr: \(statusText.stderr)")
        XCTAssertTrue(statusText.stdout.contains("active: alice"), "stdout: \(statusText.stdout)")
        XCTAssertTrue(statusText.stdout.contains("復原未完成"), "status stdout should annotate recovery incomplete: \(statusText.stdout)")
        XCTAssertTrue(store.journalExists(), "journal.json must be preserved by status")

        // D4: `status --json` still exits 0, preserves journal, outputs valid JSON with recovery_pending: true
        let statusJSON = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(statusJSON.exitCode, 0, "status --json must remain exit 0; stderr: \(statusJSON.stderr)")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusJSON.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(obj["active"] as? String, "alice")
        XCTAssertEqual(obj["gen"] as? Int, 3)
        XCTAssertEqual(obj["recovery_pending"] as? Bool, true, "status --json must annotate recovery_pending=true; stdout: \(statusJSON.stdout)")
        XCTAssertTrue(store.journalExists(), "journal.json must be preserved by status --json")

        // D5: Also verify when stale `switching` marker coexists with residual journal + live_read_fail
        try store.saveSwitching(SwitchingMarker(target: "bob", startedAt: ISODateCoding.format(now), pid: getpid()))
        let statusWithSwitching = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(statusWithSwitching.exitCode, 0, "status --json with stale switching + journal + keychain fail must still exit 0; stderr: \(statusWithSwitching.stderr)")
        let obj2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusWithSwitching.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(obj2["recovery_pending"] as? Bool, true)
        XCTAssertTrue(store.journalExists())

        // D6: Real `agy-swap-test` binary end-to-end check for run (exit 1, no spawn) & status (exit 0)
        let swapTestBin = try binaryURL(named: "agy-swap-test")
        let cliRun = try runProcess(
            executable: swapTestBin,
            arguments: [
                "run",
                "--an-file", anFile.path,
                "--test-dir", harness.rootDir.path,
                "--agy-bin", fakeAgy.path,
                "--"
            ]
        )
        XCTAssertEqual(cliRun.exitCode, 1, "CLI run stderr: \(cliRun.stderr)")
        XCTAssertTrue(cliRun.stderr.contains("殘留切換紀錄無法復原（鑰匙圈讀取失敗）"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path))
        XCTAssertTrue(store.journalExists())

        let cliStatus = try runProcess(
            executable: swapTestBin,
            arguments: ["status", "--json", "--test-dir", harness.rootDir.path]
        )
        XCTAssertEqual(cliStatus.exitCode, 0, "CLI status stderr: \(cliStatus.stderr)")
        let cliObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(cliStatus.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(cliObj["recovery_pending"] as? Bool, true)
        XCTAssertTrue(store.journalExists())
    }

    // MARK: - Task B (additional): injected waitpidHandler covers EINTR retry & forwardedSignal != 0

    func testTaskB_InjectedWaitpidRetriesEintrAndRespectsForwardedSignal() throws {
        let harness = try TestHarness(name: "r2-task-b-injected")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T02:00:00Z")!
        let store = harness.makeStore()
        let lockMgr = LockManager(stateStore: store)
        let registry = RunningRegistry(stateStore: store)
        let anFile = harness.rootDir.appendingPathComponent("b-inj.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // Subcase 1: EINTR is retried until real waitpid succeeds and preserves child exit code 7
        do {
            let output = CapturingOutputSink()
            let env = RuntimeEnvironment(
                buildMode: .testing,
                stateDirectory: harness.stateDir,
                keychain: harness.makeKeychain(),
                processInspector: FileProcessInspector(testDirectory: harness.rootDir, agyBinaryPath: "/bin/sh"),
                clock: FixedClock(date: now),
                agyBinaryPath: nil,
                injectConfig: InjectConfig(),
                output: output
            )
            var eintrCount = 0
            let executor = RunExecutor(
                environment: env,
                stateStore: store,
                lockManager: lockMgr,
                runningRegistry: registry,
                manageSignalsAndProcessGroup: false,
                waitpidHandler: { pid, status, options in
                    if eintrCount < 2 {
                        eintrCount += 1
                        return (-1, EINTR)
                    }
                    let rc = Darwin.waitpid(pid, status, options)
                    return (rc, errno)
                }
            )
            let code = executor.execute(
                anFilePath: anFile.path,
                foreground: false,
                expectAccount: nil,
                agyBinOverride: "/bin/sh",
                childArgs: ["-c", "exit 7"],
                lockTimeout: 2.0
            )
            XCTAssertEqual(eintrCount, 2)
            XCTAssertEqual(code, 7, "EINTR must be retried; stderr: \(output.stderr)")
            XCTAssertFalse(output.stderr.contains("waitpid 失敗"))
        }

        // Subcase 2: waitpid fails after SIGTERM was forwarded -> logs errno and returns 128 + SIGTERM
        do {
            let output = CapturingOutputSink()
            let env = RuntimeEnvironment(
                buildMode: .testing,
                stateDirectory: harness.stateDir,
                keychain: harness.makeKeychain(),
                processInspector: FileProcessInspector(testDirectory: harness.rootDir, agyBinaryPath: "/bin/sleep"),
                clock: FixedClock(date: now),
                agyBinaryPath: nil,
                injectConfig: InjectConfig(),
                output: output
            )
            var callCount = 0
            let executor = RunExecutor(
                environment: env,
                stateStore: store,
                lockManager: lockMgr,
                runningRegistry: registry,
                manageSignalsAndProcessGroup: true,
                waitpidHandler: { pid, status, options in
                    callCount += 1
                    if callCount == 1 {
                        // Trigger SIGTERM delivery to `RunExecutor`'s signal handler while child is running.
                        _ = Darwin.kill(getpid(), SIGTERM)
                        return (0, 0)
                    }
                    // On next poll (after RunExecutor forwarded SIGTERM to child), reap child ourselves
                    // so subsequent Darwin.waitpid naturally returns (-1, ECHILD) without leaving a zombie.
                    _ = Darwin.kill(pid, SIGKILL)
                    var dummy: Int32 = 0
                    while Darwin.waitpid(pid, &dummy, 0) < 0 && errno == EINTR {}
                    let rc = Darwin.waitpid(pid, status, options)
                    return (rc, errno)
                }
            )
            // Use foreground: true so setpgid is NOT invoked on the XCTest host process.
            let code = executor.execute(
                anFilePath: anFile.path,
                foreground: true,
                expectAccount: nil,
                agyBinOverride: "/bin/sleep",
                childArgs: ["30"],
                lockTimeout: 2.0
            )
            XCTAssertEqual(code, 128 + SIGTERM, "stderr: \(output.stderr)")
            XCTAssertTrue(output.stderr.contains("waitpid 失敗（errno \(ECHILD)）"), "stderr: \(output.stderr)")
        }
    }

    // MARK: - Task C (additional): deterministic proof that live child is SIGKILLed + reaped synchronously

    func testTaskC_RegisterFailureKillsLiveChildSynchronouslyAndViaCLI() throws {
        let harness = try TestHarness(name: "r2-task-c-sync")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T02:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()
        let lockMgr = LockManager(stateStore: store)
        let registry = RunningRegistry(stateStore: store)

        let runningDir = store.runningDirectoryURL
        try FileManager.default.createDirectory(at: runningDir, withIntermediateDirectories: true, attributes: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: runningDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runningDir.path)
        }

        let pidFile = harness.rootDir.appendingPathComponent("live-child.pid")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "live-child.sh",
            body: "#!/bin/sh\nprintf '%s\\n' \"$$\" > \"\(pidFile.path).tmp\" && /bin/mv -f \"\(pidFile.path).tmp\" \"\(pidFile.path)\"\nexec /bin/sleep 30\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("c-sync.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        var spawnedPID: pid_t = 0
        var childWasAliveBeforeFail = false
        let output = CapturingOutputSink()
        let env = RuntimeEnvironment(
            buildMode: .testing,
            stateDirectory: harness.stateDir,
            keychain: harness.makeKeychain(),
            processInspector: FileProcessInspector(testDirectory: harness.rootDir, agyBinaryPath: fakeAgy.path),
            clock: FixedClock(date: now),
            agyBinaryPath: nil,
            injectConfig: InjectConfig(),
            output: output
        )
        let executor = RunExecutor(
            environment: env,
            stateStore: store,
            lockManager: lockMgr,
            runningRegistry: registry,
            manageSignalsAndProcessGroup: false,
            registerHandler: { pid, ts in
                spawnedPID = pid
                // Wait until the spawned child confirms it is running, proving it is live before register fails.
                let deadline = Date().addingTimeInterval(10.0)
                while !FileManager.default.fileExists(atPath: pidFile.path) && Date() < deadline {
                    Darwin.usleep(10_000)
                }
                childWasAliveBeforeFail = (Darwin.kill(pid, 0) == 0)
                // Now invoke the real read-only RunningRegistry so it fails with EACCES.
                try registry.register(pid: pid, at: ts)
            }
        )

        let code = executor.execute(
            anFilePath: anFile.path,
            foreground: false,
            expectAccount: nil,
            agyBinOverride: fakeAgy.path,
            childArgs: [],
            lockTimeout: 2.0
        )

        XCTAssertEqual(code, 1, "stderr: \(output.stderr)")
        XCTAssertGreaterThan(spawnedPID, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pidFile.path), "live child must have written pidFile before register failed")
        let recordedPID = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(recordedPID, spawnedPID)
        XCTAssertTrue(childWasAliveBeforeFail, "child should have been alive when register failed")
        XCTAssertTrue(output.stderr.contains("登記子程序失敗"), "stderr: \(output.stderr)")

        // Immediately on return (no sleep): child MUST already be dead AND reaped (ESRCH, not zombie).
        let killRC = Darwin.kill(spawnedPID, 0)
        let killErr = errno
        XCTAssertEqual(killRC, -1, "child pid=\(spawnedPID) still alive or zombie immediately after register failure")
        XCTAssertEqual(killErr, ESRCH, "expected ESRCH (already reaped by waitpid), got errno=\(killErr)")

        // Verify spawn.lock was released.
        let excl = try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(2.0))
        XCTAssertNotNil(excl, "spawn.lock must be released")
        excl?.release()

        // Also run real `agy-swap-test` CLI binary against the read-only running/ directory.
        let swapTestBin = try binaryURL(named: "agy-swap-test")
        let cliPidFile = harness.rootDir.appendingPathComponent("cli-child.pid")
        let cliFakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "cli-child.sh",
            body: "#!/bin/sh\nprintf '%s\\n' \"$$\" > \"\(cliPidFile.path).tmp\" && /bin/mv -f \"\(cliPidFile.path).tmp\" \"\(cliPidFile.path)\"\nexec /bin/sleep 30\n"
        )
        try harness.writeInject(InjectConfig(registerWaitFile: cliPidFile.path))
        defer { harness.clearInject() }
        let cliRes = try runProcess(
            executable: swapTestBin,
            arguments: [
                "run",
                "--an-file", anFile.path,
                "--test-dir", harness.rootDir.path,
                "--agy-bin", cliFakeAgy.path,
                "--"
            ]
        )
        XCTAssertEqual(cliRes.exitCode, 1, "CLI register failure stderr: \(cliRes.stderr)")
        XCTAssertTrue(cliRes.stderr.contains("登記子程序失敗"), "CLI stderr: \(cliRes.stderr)")
        let excl2 = try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(2.0))
        XCTAssertNotNil(excl2, "spawn.lock must be released after CLI register failure")
        excl2?.release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: cliPidFile.path), "CLI child pidFile must exist to verify reap")
        let cliPidText = try String(contentsOf: cliPidFile, encoding: .utf8)
        let cpid = try XCTUnwrap(Int32(cliPidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThan(cpid, 0)
        XCTAssertEqual(Darwin.kill(cpid, 0), -1, "CLI child pid=\(cpid) still alive or zombie")
        XCTAssertEqual(errno, ESRCH, "expected ESRCH (already reaped)")
    }

    private func runProcess(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) throws -> CLIRunResult {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let exitCode: Int32 = proc.terminationReason == .uncaughtSignal
            ? (128 + proc.terminationStatus)
            : proc.terminationStatus
        return CLIRunResult(
            exitCode: exitCode,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
