import Darwin
import Foundation
import XCTest
@testable import AgySwapCore

final class Round4Tests: XCTestCase {
    private func binaryURL(named name: String) throws -> URL {
        let bundleDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        XCTFail("Built binary '\(name)' not found next to test bundle at \(bundleDir.path)")
        throw NSError(domain: "Round4Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing built binary \(name)"])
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
        XCTAssertEqual(harness.runCLI(["use", "alice", "--no-verify"], now: now).exitCode, 0)
        // active = alice, gen = 3, live = tok-alice
    }

    /// Spawns a separate Python process that acquires `LOCK_EX` on `lockPath`, creates `readyFile`
    /// once the lock is held, and holds it for `holdSeconds` (or until killed if `holdSeconds == nil`).
    private func spawnLockHolderProcess(
        lockPath: String,
        readyFile: URL,
        holdSeconds: Double?
    ) throws -> Process {
        let holdSnippet: String
        if let holdSeconds {
            holdSnippet = "time.sleep(\(holdSeconds))"
        } else {
            holdSnippet = "time.sleep(60)"
        }
        let script = """
        import fcntl, os, sys, time
        fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o644)
        fcntl.flock(fd, fcntl.LOCK_EX)
        os.ftruncate(fd, 0)
        os.lseek(fd, 0, os.SEEK_SET)
        os.write(fd, f"{os.getpid()}\\n".encode())
        tmp_ready = sys.argv[2] + ".tmp"
        with open(tmp_ready, "w") as fp:
            fp.write(str(os.getpid()))
        os.replace(tmp_ready, sys.argv[2])
        \(holdSnippet)
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", script, lockPath, readyFile.path]
        try proc.run()

        let deadline = Date().addingTimeInterval(10.0)
        while proc.isRunning && !FileManager.default.fileExists(atPath: readyFile.path) && Date() < deadline {
            Darwin.usleep(10_000)
        }
        guard FileManager.default.fileExists(atPath: readyFile.path) else {
            if proc.isRunning {
                _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
            }
            throw NSError(domain: "Round4Tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "lock holder process did not acquire lock in time"])
        }
        return proc
    }

    private func terminateProcess(_ proc: Process) {
        if proc.isRunning {
            _ = Darwin.kill(proc.processIdentifier, SIGKILL)
        }
        proc.waitUntilExit()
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

    // MARK: - 1. Step 3 residual journal + lock briefly held by another process -> waits, recovers, launches

    func testStep3ResidualJournalLockReleasedWithinBudgetRecoversAndLaunches() throws {
        let harness = try TestHarness(name: "r4-step3-recover")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()
        // Live slot already holds bob (simulating crash / rollback failure after live slot changed)
        try harness.writeLiveCredential(token: "tok-bob")
        XCTAssertFalse(store.journalExists(), "journal must be absent before step 1 so step 3 handles recovery")

        let ranMarker = harness.rootDir.appendingPathComponent("fake-agy-ran")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy.sh",
            body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("r4-recover.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        let readyFile = harness.rootDir.appendingPathComponent("holder-ready")
        var holderProc: Process?
        defer {
            if let holderProc { terminateProcess(holderProc) }
        }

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
        let lockMgr = LockManager(stateStore: store)
        var hookInvoked = false
        let executor = RunExecutor(
            environment: env,
            stateStore: store,
            lockManager: lockMgr,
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
                holderProc = try self.spawnLockHolderProcess(
                    lockPath: store.lockFileURL.path,
                    readyFile: readyFile,
                    holdSeconds: 0.4
                )
            }
        )

        let start = Date()
        let exitCode = executor.execute(
            anFilePath: anFile.path,
            foreground: false,
            expectAccount: nil,
            agyBinOverride: fakeAgy.path,
            childArgs: [],
            lockTimeout: 5.0
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(hookInvoked)
        XCTAssertEqual(exitCode, 0, "run should wait for lock release, recover journal, and launch; stderr: \(output.stderr)")
        XCTAssertGreaterThanOrEqual(elapsed, 0.35, "run should have waited for the other process to release lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ranMarker.path), "fake agy must be launched after recovery")
        XCTAssertFalse(store.journalExists(), "journal.json must be recovered and deleted before launching agy")

        let state = try store.loadState()
        XCTAssertEqual(state.active, "bob")
        XCTAssertEqual(state.gen, 4)
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "bob 4\n")
        XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\trecovered") }))

        // Verify neither spawn.lock nor state lock is left held by run
        let exclSpawn = try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(2.0))
        XCTAssertNotNil(exclSpawn, "spawn.lock must be released")
        exclSpawn?.release()
        let exclState = try lockMgr.tryAcquireStateLockNonBlocking()
        XCTAssertNotNil(exclState, "state lock must be released")
        exclState?.release()
    }

    // MARK: - 2. Step 3 residual journal + lock held forever -> fail-closed exit 3, no launch, locks released

    func testStep3ResidualJournalLockHeldForeverFailsClosedWithExit3() throws {
        let harness = try TestHarness(name: "r4-step3-timeout")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()
        try harness.writeLiveCredential(token: "tok-bob")
        XCTAssertFalse(store.journalExists())

        let ranMarker = harness.rootDir.appendingPathComponent("fake-agy-ran")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy.sh",
            body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("r4-timeout.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // Pre-acquire state lock in another process BEFORE `execute` starts (step 1 skips lock
        // when journal.json does not exist yet), so `elapsed` measures step 3 polling accurately
        // without Python startup overhead skewing the budget.
        let readyFile = harness.rootDir.appendingPathComponent("holder-forever-ready")
        var holderProc: Process? = try spawnLockHolderProcess(
            lockPath: store.lockFileURL.path,
            readyFile: readyFile,
            holdSeconds: nil
        )
        defer {
            if let holderProc { terminateProcess(holderProc) }
        }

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
        let lockMgr = LockManager(stateStore: store)
        var hookInvoked = false
        let executor = RunExecutor(
            environment: env,
            stateStore: store,
            lockManager: lockMgr,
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

        let start = Date()
        let exitCode = executor.execute(
            anFilePath: anFile.path,
            foreground: false,
            expectAccount: nil,
            agyBinOverride: fakeAgy.path,
            childArgs: [],
            lockTimeout: 1.0
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(hookInvoked)
        XCTAssertEqual(exitCode, AgySwapExitCode.lockTimeout, "must fail-closed with exit 3 when lock stays busy; stderr: \(output.stderr)")
        XCTAssertTrue(
            output.stderr.contains("殘留切換紀錄尚未復原且狀態鎖被占用"),
            "expected lock-busy recovery error on stderr, got: \(output.stderr)"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path), "fake agy must NOT be launched")
        XCTAssertTrue(store.journalExists(), "journal.json must remain preserved")
        XCTAssertGreaterThanOrEqual(elapsed, 0.90, "should have retried until remaining budget elapsed")
        XCTAssertLessThan(elapsed, 5.0, "must respect total budget from run start")

        // Verify run released its own spawn.lock
        let exclSpawn = try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(2.0))
        XCTAssertNotNil(exclSpawn, "spawn.lock must be released on exit 3")
        exclSpawn?.release()

        // Once the external holder exits, state lock must also be free (not held by run)
        if let holderProc { terminateProcess(holderProc) }
        holderProc = nil
        let exclState = try lockMgr.tryAcquireStateLockNonBlocking()
        XCTAssertNotNil(exclState, "state lock must not be held by run")
        exclState?.release()
    }

    // MARK: - 3. Real CLI (`agy-swap-test`) cross-process tests: delayed release & always busy

    func testCLICrossProcessResidualJournalLockReleasedAndHeldForever() throws {
        let swapTestBin = try binaryURL(named: "agy-swap-test")

        // Subcase A: External switcher holds lock + spawn.lock EX, writes journal.json, releases
        // spawn.lock first, then releases lock 0.25s later -> `agy-swap-test run` waits, recovers, launches.
        do {
            let harness = try TestHarness(name: "r4-cli-recover")
            defer { harness.cleanup() }

            let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
            try setupAliceAndBob(harness, now: now)
            let store = harness.makeStore()
            try harness.writeLiveCredential(token: "tok-bob")

            let ranMarker = harness.rootDir.appendingPathComponent("cli-ran-a")
            let fakeAgy = try makeExecutableScript(
                in: harness.rootDir,
                name: "fake-agy-a.sh",
                body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
            )
            let anFile = harness.rootDir.appendingPathComponent("cli-a.an")
            FileManager.default.createFile(atPath: anFile.path, contents: Data())

            let readyFile = harness.rootDir.appendingPathComponent("switcher-ready")
            let switcherScript = """
            import fcntl, json, os, sys, time
            state_dir, ready_path = sys.argv[1], sys.argv[2]
            os.makedirs(state_dir, exist_ok=True)
            lock_fd = os.open(os.path.join(state_dir, "lock"), os.O_CREAT | os.O_RDWR, 0o644)
            spawn_fd = os.open(os.path.join(state_dir, "spawn.lock"), os.O_CREAT | os.O_RDWR, 0o644)
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            fcntl.flock(spawn_fd, fcntl.LOCK_EX)
            ready_tmp = ready_path + ".tmp"
            with open(ready_tmp, "w") as fp:
                fp.write("ready")
            os.replace(ready_tmp, ready_path)
            # Wait briefly so `agy-swap-test run` passes step 1 (no journal yet) and waits on spawn.lock
            time.sleep(0.3)
            # Simulate Step 7 rollback failure: atomically write residual journal.json, release spawn.lock BEFORE lock
            journal_path = os.path.join(state_dir, "journal.json")
            journal_tmp = journal_path + ".tmp"
            with open(journal_tmp, "w") as fp:
                json.dump({
                    "from": "alice",
                    "to": "bob",
                    "gen": 3,
                    "pool": "gemini",
                    "command": "switch-for",
                    "started_at": "2026-11-22T03:00:00Z"
                }, fp)
            os.replace(journal_tmp, journal_path)
            fcntl.flock(spawn_fd, fcntl.LOCK_UN)
            os.close(spawn_fd)
            time.sleep(0.4)
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
            os.close(lock_fd)
            """
            let switcher = Process()
            switcher.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            switcher.arguments = ["-c", switcherScript, store.stateDirectory.path, readyFile.path]
            try switcher.run()
            defer { terminateProcess(switcher) }

            let readyDeadline = Date().addingTimeInterval(10.0)
            while switcher.isRunning && !FileManager.default.fileExists(atPath: readyFile.path) && Date() < readyDeadline {
                Darwin.usleep(10_000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path), "mock switcher did not start")

            let res = try runProcess(
                executable: swapTestBin,
                arguments: [
                    "run",
                    "--an-file", anFile.path,
                    "--test-dir", harness.rootDir.path,
                    "--agy-bin", fakeAgy.path,
                    "--lock-wait", "5s",
                    "--"
                ]
            )
            switcher.waitUntilExit()

            XCTAssertEqual(res.exitCode, 0, "CLI run should recover after delayed lock release; stderr: \(res.stderr)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: ranMarker.path), "fake agy must be launched")
            XCTAssertFalse(store.journalExists(), "journal.json must be recovered and deleted")
            XCTAssertEqual(try store.loadState().active, "bob")
            XCTAssertEqual(try store.loadState().gen, 4)
            XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "bob 4\n")
            XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\trecovered") }))
        }

        // Subcase B: journal.json exists from the start and another process holds lock continuously
        // (without holding spawn.lock). Step 1 exhausts the budget; Step 3 must NOT double-wait and
        // must fail-closed with exit 3, exact stderr, no launch, and spawn.lock released.
        do {
            let harness = try TestHarness(name: "r4-cli-busy")
            defer { harness.cleanup() }

            let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
            try setupAliceAndBob(harness, now: now)
            let store = harness.makeStore()
            try harness.writeLiveCredential(token: "tok-bob")
            try store.saveJournal(JournalEntry(
                from: "alice",
                to: "bob",
                gen: 3,
                pool: "gemini",
                command: "switch-for",
                startedAt: ISODateCoding.format(now)
            ))

            let ranMarker = harness.rootDir.appendingPathComponent("cli-ran-b")
            let fakeAgy = try makeExecutableScript(
                in: harness.rootDir,
                name: "fake-agy-b.sh",
                body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
            )
            let anFile = harness.rootDir.appendingPathComponent("cli-b.an")
            FileManager.default.createFile(atPath: anFile.path, contents: Data())

            let readyFile = harness.rootDir.appendingPathComponent("busy-ready")
            let holder = try spawnLockHolderProcess(
                lockPath: store.lockFileURL.path,
                readyFile: readyFile,
                holdSeconds: nil
            )
            defer { terminateProcess(holder) }

            let start = Date()
            let res = try runProcess(
                executable: swapTestBin,
                arguments: [
                    "run",
                    "--an-file", anFile.path,
                    "--test-dir", harness.rootDir.path,
                    "--agy-bin", fakeAgy.path,
                    "--lock-wait", "1500ms",
                    "--"
                ]
            )
            let elapsed = Date().timeIntervalSince(start)

            XCTAssertEqual(res.exitCode, AgySwapExitCode.lockTimeout, "CLI run must exit 3 when lock stays busy; stderr: \(res.stderr)")
            XCTAssertTrue(
                res.stderr.contains("殘留切換紀錄尚未復原且狀態鎖被占用"),
                "CLI stderr mismatch: \(res.stderr)"
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path), "fake agy must NOT be launched")
            XCTAssertTrue(store.journalExists(), "journal.json must stay preserved")
            XCTAssertGreaterThanOrEqual(elapsed, 1.35)
            XCTAssertLessThan(elapsed, 2.8, "Step 1 + Step 3 must share the single budget from run start (no 2x wait)")

            let lockMgr = LockManager(stateStore: store)
            let exclSpawn = try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(2.0))
            XCTAssertNotNil(exclSpawn, "spawn.lock must be released after exit 3")
            exclSpawn?.release()
        }
    }

    // MARK: - 4. Anti-deadlock guards (switching-only without journal; journal cleared by another holder)

    func testStep3SwitchingOnlyWithoutJournalDoesNotDeadlockLiveSwitcher() throws {
        let harness = try TestHarness(name: "r4-switching-no-deadlock")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()

        let ranMarker = harness.rootDir.appendingPathComponent("fake-agy-ran")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy.sh",
            body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("r4-switching.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // Pre-acquire state lock before execute (Step 1 skips lock when journal.json does not exist)
        // so Python startup latency does not pollute `elapsed`.
        let readyFile = harness.rootDir.appendingPathComponent("switcher-step2-ready")
        let holderProc = try spawnLockHolderProcess(
            lockPath: store.lockFileURL.path,
            readyFile: readyFile,
            holdSeconds: nil
        )
        defer { terminateProcess(holderProc) }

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
            lockManager: LockManager(stateStore: store),
            runningRegistry: RunningRegistry(stateStore: store),
            manageSignalsAndProcessGroup: false,
            afterSpawnLockHook: {
                // Simulate a live SwitchEngine at Step 2: holds lock + wrote switching, NO journal.json,
                // waiting at Step 3 for our spawn.lock SH to release.
                try store.saveSwitching(SwitchingMarker(target: "bob", startedAt: ISODateCoding.format(now), pid: getpid()))
            }
        )

        let start = Date()
        let exitCode = executor.execute(
            anFilePath: anFile.path,
            foreground: false,
            expectAccount: nil,
            agyBinOverride: fakeAgy.path,
            childArgs: [],
            lockTimeout: 5.0
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(exitCode, 0, "live switcher at Step 2 (switching only, no journal) must NOT block or fail run; stderr: \(output.stderr)")
        XCTAssertLessThan(elapsed, 3.5, "must not wait on lock when only switching marker exists")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ranMarker.path))
    }

    func testStep3JournalRecoveredByOtherHolderExitsPollWithoutDeadlock() throws {
        let harness = try TestHarness(name: "r4-journal-cleared-by-other")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        let store = harness.makeStore()
        try harness.writeLiveCredential(token: "tok-bob")

        let ranMarker = harness.rootDir.appendingPathComponent("fake-agy-ran")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy.sh",
            body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("r4-other-recovered.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        let readyFile = harness.rootDir.appendingPathComponent("other-holder-ready")
        var otherProc: Process?
        defer {
            if let otherProc { terminateProcess(otherProc) }
        }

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
            lockManager: LockManager(stateStore: store),
            runningRegistry: RunningRegistry(stateStore: store),
            manageSignalsAndProcessGroup: false,
            afterSpawnLockHook: {
                try store.saveJournal(JournalEntry(
                    from: "alice",
                    to: "bob",
                    gen: 3,
                    pool: "gemini",
                    command: "switch-for",
                    startedAt: ISODateCoding.format(now)
                ))
                // Another process holds lock, finishes recovery after 0.25s (updates state.json & unlinks journal.json),
                // then KEEPS holding lock (simulating a SwitchEngine immediately proceeding to Step 3 waiting for our spawn.lock).
                let script = """
                import fcntl, json, os, sys, time
                state_dir, ready_path = sys.argv[1], sys.argv[2]
                lock_fd = os.open(os.path.join(state_dir, "lock"), os.O_CREAT | os.O_RDWR, 0o644)
                fcntl.flock(lock_fd, fcntl.LOCK_EX)
                ready_tmp = ready_path + ".tmp"
                with open(ready_tmp, "w") as fp:
                    fp.write("ready")
                os.replace(ready_tmp, ready_path)
                time.sleep(0.25)
                state_path = os.path.join(state_dir, "state.json")
                with open(state_path, "r") as fp:
                    st = json.load(fp)
                st["active"] = "bob"
                st["gen"] = 4
                tmp_path = state_path + ".tmp"
                with open(tmp_path, "w") as fp:
                    json.dump(st, fp)
                os.rename(tmp_path, state_path)
                os.unlink(os.path.join(state_dir, "journal.json"))
                # Keep holding lock to verify run does not deadlock waiting for lock after journal is gone
                time.sleep(60)
                """
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                p.arguments = ["-c", script, store.stateDirectory.path, readyFile.path]
                try p.run()
                otherProc = p
                let deadline = Date().addingTimeInterval(10.0)
                while p.isRunning && !FileManager.default.fileExists(atPath: readyFile.path) && Date() < deadline {
                    Darwin.usleep(10_000)
                }
                guard FileManager.default.fileExists(atPath: readyFile.path) else {
                    throw NSError(domain: "Round4Tests", code: 3, userInfo: [NSLocalizedDescriptionKey: "other holder process did not acquire lock in time"])
                }
            }
        )

        let start = Date()
        let exitCode = executor.execute(
            anFilePath: anFile.path,
            foreground: false,
            expectAccount: nil,
            agyBinOverride: fakeAgy.path,
            childArgs: [],
            lockTimeout: 5.0
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(exitCode, 0, "run should proceed once other holder removes journal.json; stderr: \(output.stderr)")
        XCTAssertGreaterThanOrEqual(elapsed, 0.20)
        XCTAssertLessThan(elapsed, 3.5, "must exit poll as soon as journal.json is cleared")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ranMarker.path))
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "bob 4\n")
    }
}
