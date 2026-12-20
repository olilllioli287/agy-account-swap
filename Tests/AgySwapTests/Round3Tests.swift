import Darwin
import Foundation
import XCTest
@testable import AgySwapCore

private final class FailingListBackupKeychainStore: KeychainStore {
    private let base: KeychainStore
    var failList: Bool

    init(base: KeychainStore, failList: Bool = true) {
        self.base = base
        self.failList = failList
    }

    func readActiveSlot() throws -> Data? { try base.readActiveSlot() }
    func writeActiveSlot(_ data: Data) throws { try base.writeActiveSlot(data) }
    func readActiveSlotForVerification() throws -> Data? { try base.readActiveSlotForVerification() }
    func writeActiveSlotRollback(_ data: Data) throws { try base.writeActiveSlotRollback(data) }
    func readBackupSlot(account: String) throws -> Data? { try base.readBackupSlot(account: account) }
    func writeBackupSlot(account: String, data: Data) throws { try base.writeBackupSlot(account: account, data: data) }

    func listBackupAccounts() throws -> [String] {
        if failList {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.backupService,
                account: "*",
                detail: "simulated keychain unavailable"
            )
        }
        return try base.listBackupAccounts()
    }
}

final class Round3Tests: XCTestCase {
    private func binaryURL(named name: String) throws -> URL {
        let bundleDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        XCTFail("Built binary '\(name)' not found next to test bundle at \(bundleDir.path)")
        throw NSError(domain: "Round3Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing built binary \(name)"])
    }

    private func makeExecutableScript(in dir: URL, name: String, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeFakeUsagePassScript(
        in dir: URL,
        name: String = "fake-agy-pass.sh",
        argsLog: URL? = nil,
        extraStderr: String = ""
    ) throws -> URL {
        let logSnippet: String
        if let argsLog {
            logSnippet = "printf '%s\\n' \"$*\" >> \"\(argsLog.path)\"\n"
        } else {
            logSnippet = ""
        }
        let errSnippet = extraStderr.isEmpty ? "" : "printf '%s\\n' \"\(extraStderr)\" >&2\n"
        return try makeExecutableScript(
            in: dir,
            name: name,
            body: """
            #!/bin/sh
            \(logSnippet)\(errSnippet)printf 'Gemini Models\\tWeekly Limit Remaining\\t80%%\\t2026-11-25T00:25:46Z\\n'
            printf 'Gemini Models\\tFive Hour Limit Remaining\\t80%%\\t2026-11-22T05:00:00Z\\n'
            exit 0
            """
        )
    }

    private func setupAliceAndBob(_ harness: TestHarness, now: Date, fakePassBin: URL? = nil) throws {
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-bob")
        XCTAssertEqual(harness.runCLI(["save", "bob"], now: now).exitCode, 0)
        var useArgs = ["use", "alice"]
        if let fakePassBin {
            useArgs.append(contentsOf: ["--agy-bin", fakePassBin.path])
        }
        XCTAssertEqual(harness.runCLI(useArgs, now: now).exitCode, 0)
        // active = alice, gen = 3, live = tok-alice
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

    // MARK: - Part I Item 1: `use <active>` unverified live logs `unverified-live`

    func testPartI_Item1_UseActiveUnverifiedLiveLogsUnverifiedLiveReason() throws {
        let harness = try TestHarness(name: "r3-p1-item1")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        // Subcase 1: live slot matches no saved backup -> exit 0, stderr warning, swap.log reason == unverified-live
        try harness.writeLiveCredential(token: "tok-stranger")
        let beforeCount = harness.readSwapLogLines().count
        let res1 = harness.runCLI(["use", "alice"], now: now)
        XCTAssertEqual(res1.exitCode, 0)
        XCTAssertTrue(res1.stderr.contains("無法確認實際登入帳號"))
        let lines1 = harness.readSwapLogLines()
        XCTAssertEqual(lines1.count, beforeCount + 1)
        let last1 = try XCTUnwrap(lines1.last)
        XCTAssertTrue(last1.hasSuffix("\tuse\talice\talice\t-\t0\tunverified-live"), "expected unverified-live, got: \(last1)")

        // Subcase 2: live_read_fail -> exit 0, stderr warning, swap.log reason == unverified-live
        try harness.writeInject(InjectConfig(liveReadFail: true))
        let res2 = harness.runCLI(["use", "alice"], now: now)
        XCTAssertEqual(res2.exitCode, 0)
        XCTAssertTrue(res2.stderr.contains("無法確認實際登入帳號"))
        let last2 = try XCTUnwrap(harness.readSwapLogLines().last)
        XCTAssertTrue(last2.hasSuffix("\tuse\talice\talice\t-\t0\tunverified-live"), "expected unverified-live on read fail, got: \(last2)")
        harness.clearInject()

        // Subcase 3: live slot missing -> exit 0, stderr warning, swap.log reason == unverified-live
        let liveSlotURL = harness.keychainDir
            .appendingPathComponent(KeychainSlot.activeService, isDirectory: true)
            .appendingPathComponent(KeychainSlot.activeAccount)
        try FileManager.default.removeItem(at: liveSlotURL)
        let res3 = harness.runCLI(["use", "alice"], now: now)
        XCTAssertEqual(res3.exitCode, 0)
        XCTAssertTrue(res3.stderr.contains("無法確認實際登入帳號"))
        let last3 = try XCTUnwrap(harness.readSwapLogLines().last)
        XCTAssertTrue(last3.hasSuffix("\tuse\talice\talice\t-\t0\tunverified-live"), "expected unverified-live on missing slot, got: \(last3)")
    }

    // MARK: - Part I Item 2: `status` reports keychain error when listBackupAccounts fails

    func testPartI_Item2_StatusReportsKeychainErrorWhenListBackupAccountsFails() throws {
        let harness = try TestHarness(name: "r3-p1-item2")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        let failingKC = FailingListBackupKeychainStore(base: harness.makeKeychain(), failList: true)

        func runStatus(json: Bool, keychain: KeychainStore) throws -> CLIRunResult {
            let output = CapturingOutputSink()
            let env = RuntimeEnvironment(
                buildMode: .testing,
                stateDirectory: harness.stateDir,
                keychain: keychain,
                processInspector: FileProcessInspector(testDirectory: harness.rootDir),
                clock: FixedClock(date: now),
                agyBinaryPath: nil,
                injectConfig: InjectConfig(),
                output: output
            )
            let app = AgySwapApplication(environment: env, manageSignalsAndProcessGroup: false)
            var args = ["status", "--test-dir", harness.rootDir.path]
            if json { args.insert("--json", at: 1) }
            let parsed = try CLIParser.parse(arguments: args, buildMode: .testing)
            let code = app.run(parsed: parsed)
            return CLIRunResult(exitCode: code, stdout: output.stdout, stderr: output.stderr)
        }

        // Human-readable output must report read failure and NOT "(none)"
        let textRes = try runStatus(json: false, keychain: failingKC)
        XCTAssertEqual(textRes.exitCode, 0, "stderr: \(textRes.stderr)")
        XCTAssertTrue(
            textRes.stdout.contains("accounts: (讀取失敗，鑰匙圈暫時不可用)"),
            "expected failure message in status text, got:\n\(textRes.stdout)"
        )
        XCTAssertFalse(textRes.stdout.contains("accounts: (none)"), "must not show (none) on keychain failure")

        // JSON output must include accounts_error: true while keeping existing fields intact
        let jsonRes = try runStatus(json: true, keychain: failingKC)
        XCTAssertEqual(jsonRes.exitCode, 0, "stderr: \(jsonRes.stderr)")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(jsonRes.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(obj["accounts_error"] as? Bool, true, "expected accounts_error: true, got:\n\(jsonRes.stdout)")
        XCTAssertEqual(obj["active"] as? String, "alice")
        XCTAssertEqual(obj["gen"] as? Int, 3)
        XCTAssertTrue(obj["accounts"] is [[String: Any]], "accounts field must keep array format")
        XCTAssertEqual((obj["accounts"] as? [[String: Any]])?.count, 0)

        // When keychain succeeds, accounts_error MUST be omitted
        failingKC.failList = false
        let okJsonRes = try runStatus(json: true, keychain: failingKC)
        XCTAssertEqual(okJsonRes.exitCode, 0)
        let okObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(okJsonRes.stdout.utf8)) as? [String: Any])
        XCTAssertNil(okObj["accounts_error"], "accounts_error must be omitted when listBackupAccounts succeeds")
        XCTAssertEqual((okObj["accounts"] as? [[String: Any]])?.count, 2)
    }

    // MARK: - Part I Item 3: `run` kills & reaps live child on non-EINTR waitpid failure

    func testPartI_Item3_WaitpidFailureWithLiveChildKillsAndReapsChild() throws {
        let harness = try TestHarness(name: "r3-p1-item3")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let store = harness.makeStore()
        let lockMgr = LockManager(stateStore: store)
        let registry = RunningRegistry(stateStore: store)

        let pidFile = harness.rootDir.appendingPathComponent("alive-child.pid")
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "sleep-child.sh",
            body: "#!/bin/sh\nprintf '%s\\n' \"$$\" > \"\(pidFile.path).tmp\" && /bin/mv -f \"\(pidFile.path).tmp\" \"\(pidFile.path)\"\nexec /bin/sleep 30\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("item3.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        var observedPID: pid_t = 0
        defer {
            if observedPID > 0 {
                _ = Darwin.kill(observedPID, SIGKILL)
                var st: Int32 = 0
                _ = Darwin.waitpid(observedPID, &st, WNOHANG)
            }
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

        var childWasAliveOnFailure = false
        let executor = RunExecutor(
            environment: env,
            stateStore: store,
            lockManager: lockMgr,
            runningRegistry: registry,
            manageSignalsAndProcessGroup: false,
            waitpidHandler: { pid, _, _ in
                observedPID = pid
                let deadline = Date().addingTimeInterval(10.0)
                while !FileManager.default.fileExists(atPath: pidFile.path) && Date() < deadline {
                    Darwin.usleep(10_000)
                }
                childWasAliveOnFailure = (Darwin.kill(pid, 0) == 0)
                return (-1, EINVAL)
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
        XCTAssertTrue(childWasAliveOnFailure, "child must have been alive when waitpid returned EINVAL")
        XCTAssertTrue(output.stderr.contains("waitpid 失敗（errno \(EINVAL)）"), "stderr: \(output.stderr)")
        XCTAssertGreaterThan(observedPID, 0)

        // Child MUST be SIGKILLed and reaped synchronously before execute() returns
        let probe = Darwin.kill(observedPID, 0)
        let probeErr = errno
        XCTAssertEqual(probe, -1, "live child pid=\(observedPID) was not killed/reaped after waitpid failure")
        XCTAssertEqual(probeErr, ESRCH, "expected ESRCH (reaped), got errno=\(probeErr)")

        let runningEntries = (try? FileManager.default.contentsOfDirectory(atPath: store.runningDirectoryURL.path)) ?? []
        XCTAssertTrue(runningEntries.isEmpty, "running/ entry must be unregistered")
    }

    // MARK: - Part II (Spec 4.12): C42..C48 Post-Switch Verification

    func testC42_PostSwitchVerifyPassesExit0GenPlus1AndHoldsLocks() throws {
        let harness = try TestHarness(name: "r3-c42")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let argsLog = harness.rootDir.appendingPathComponent("verify-args.log")
        let lockCheckLog = harness.rootDir.appendingPathComponent("lock-check.log")
        let fakePass = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy-c42.py",
            body: """
            #!/usr/bin/env python3
            import fcntl, os, sys
            from pathlib import Path
            with open(\(String(reflecting: argsLog.path)), "a") as f:
                f.write(" ".join(sys.argv[1:]) + "\\n")
            state_dir = Path(\(String(reflecting: harness.stateDir.path)))
            def is_locked(p, shared_probe=False):
                fd = os.open(str(p), os.O_RDWR)
                try:
                    mode = (fcntl.LOCK_SH if shared_probe else fcntl.LOCK_EX) | fcntl.LOCK_NB
                    fcntl.flock(fd, mode)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    return False
                except BlockingIOError:
                    return True
                finally:
                    os.close(fd)
            lock_held = is_locked(state_dir / "lock", False)
            spawn_held = is_locked(state_dir / "spawn.lock", True)
            switching_exists = (state_dir / "switching").exists()
            running_dir = state_dir / "running"
            running_entries = list(running_dir.iterdir()) if running_dir.exists() else []
            with open(\(String(reflecting: lockCheckLog.path)), "w") as f:
                f.write(f"lock={lock_held} spawn={spawn_held} switching={switching_exists} running={len(running_entries)}\\n")
            sys.stderr.write("SECRET-VERIFY-TOKEN-999\\n")
            sys.stdout.write("Gemini Models\\tWeekly Limit Remaining\\t85%\\t2026-11-25T00:00:00Z\\n")
            sys.stdout.write("SECRET-VERIFY-STDOUT-888\\n")
            sys.exit(0)
            """
        )

        try setupAliceAndBob(harness, now: now, fakePassBin: fakePass)
        let store = harness.makeStore()
        let genBefore = try store.loadState().gen
        try? FileManager.default.removeItem(at: argsLog)

        // 1) `use bob` verification passes
        let resUse = harness.runCLI(["use", "bob", "--agy-bin", fakePass.path], now: now)
        XCTAssertEqual(resUse.exitCode, 0, "stderr: \(resUse.stderr)")
        XCTAssertFalse(resUse.stderr.contains("無法驗證登入"), "unexpected indeterminate warning: \(resUse.stderr)")
        let stateAfterUse = try store.loadState()
        XCTAssertEqual(stateAfterUse.active, "bob")
        XCTAssertEqual(stateAfterUse.gen, genBefore + 1, "C42: gen must only increment by 1")
        XCTAssertFalse(store.switchingExists())
        XCTAssertFalse(store.journalExists())

        // Verify exact args: `-p=/usage --print-timeout 60s`
        let recordedArgs = try String(contentsOf: argsLog, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(recordedArgs, "-p=/usage --print-timeout 60s")

        // Verify lock & spawn.lock were held exclusively during verification and no running/ registration occurred
        let lockInfo = try String(contentsOf: lockCheckLog, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(lockInfo, "lock=True spawn=True switching=True running=0")

        // C19 / 4.12: never leak agy stdout/stderr into agy-swap output or logs
        let logText = harness.readSwapLogLines().joined(separator: "\n")
        for haystack in [resUse.stdout, resUse.stderr, logText] {
            XCTAssertFalse(haystack.contains("SECRET-VERIFY-TOKEN-999"))
            XCTAssertFalse(haystack.contains("SECRET-VERIFY-STDOUT-888"))
        }

        // 2) `switch-for` verification passes
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "bob", "--gen", "\(stateAfterUse.gen)"], now: now).exitCode, 0)
        let resSF = harness.runCLI(["switch-for", "gemini", "--from-gen", "\(stateAfterUse.gen)", "--agy-bin", fakePass.path], now: now)
        XCTAssertEqual(resSF.exitCode, 0, "stderr: \(resSF.stderr)")
        let stateAfterSF = try store.loadState()
        XCTAssertEqual(stateAfterSF.active, "alice")
        XCTAssertEqual(stateAfterSF.gen, stateAfterUse.gen + 1)
    }

    func testC43_PostSwitchVerifyAuthFailedRollsBackExit13AndIncrementsVerifyFailures() throws {
        let harness = try TestHarness(name: "r3-c43")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let fakePass = try makeFakeUsagePassScript(in: harness.rootDir)
        try setupAliceAndBob(harness, now: now, fakePassBin: fakePass)

        // Refresh alice's live credential (same refresh_token, updated access_token/email) to verify rollback restores Step 6 content
        let refreshedAlice = harness.makeCredentialData(token: "tok-alice", email: "alice-fresh@example.com")
        try harness.writeLiveSlot(refreshedAlice)

        let countFile = harness.rootDir.appendingPathComponent("c43-count")
        let timesFile = harness.rootDir.appendingPathComponent("c43-times")
        let fakeAuthFail = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy-auth-fail.py",
            body: """
            #!/usr/bin/env python3
            import sys, time
            from pathlib import Path
            p = Path(\(String(reflecting: countFile.path)))
            n = int(p.read_text().strip()) if p.exists() else 0
            n += 1
            p.write_text(str(n))
            with open(\(String(reflecting: timesFile.path)), "a") as tf:
                tf.write(f"{time.clock_gettime(time.CLOCK_MONOTONIC):.6f}\\n")
            if n == 1:
                sys.stderr.write("Authentication required\\n")
            else:
                sys.stderr.write("error getting token source: You are not logged into Antigravity\\n")
            sys.exit(1)
            """
        )

        let store = harness.makeStore()
        let genBefore = try store.loadState().gen
        let start = Date()
        let res = harness.runCLI([
            "use", "bob",
            "--agy-bin", fakeAuthFail.path,
            "--verify-retry-delay", "150ms"
        ], now: now)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(res.exitCode, 13, "C43: expected exit 13, stderr: \(res.stderr)")
        XCTAssertGreaterThanOrEqual(elapsed, 0.14, "retry delay should be respected before second verification attempt")
        XCTAssertEqual(try String(contentsOf: countFile).trimmingCharacters(in: .whitespacesAndNewlines), "2", "must verify twice (initial + 1 retry)")
        let timestamps = try String(contentsOf: timesFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { Double($0) }
        XCTAssertEqual(timestamps.count, 2, "expected 2 monotonic timestamps")
        if timestamps.count == 2 {
            XCTAssertGreaterThanOrEqual(timestamps[1] - timestamps[0], 0.14, "gap between attempts must respect 150ms retry delay")
        }

        // Live slot rolled back to pre-switch refreshed alice; active == alice; gen == genBefore + 2
        XCTAssertEqual(harness.readLiveSlot(), refreshedAlice)
        XCTAssertEqual(harness.readBackupSlot(account: "alice"), refreshedAlice)
        let stateAfter = try store.loadState()
        XCTAssertEqual(stateAfter.active, "alice")
        XCTAssertEqual(stateAfter.gen, genBefore + 2, "C43: gen must be +2 (switch + rollback)")
        XCTAssertFalse(store.journalExists())
        XCTAssertFalse(store.switchingExists())

        // swap.log has verify-failed with exit 13
        let logLines = harness.readSwapLogLines()
        XCTAssertTrue(logLines.contains(where: { $0.contains("\t13\tverify-failed") }), "swap.log missing verify-failed: \(logLines)")

        // stderr contains exact 4.12 rollback warning
        XCTAssertTrue(
            res.stderr.contains("切換後驗證失敗（Authentication required），已回切 alice；bob 的登入可能失效，或鑰匙圈視窗尚未允許存取。"),
            "stderr was: \(res.stderr)"
        )

        // status --json shows verify_failures = 1, verify_failed_at set, invalid = false
        let statusJSON = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(statusJSON.exitCode, 0)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusJSON.stdout.utf8)) as? [String: Any])
        let accts = try XCTUnwrap(obj["accounts"] as? [[String: Any]])
        let bobInfo = try XCTUnwrap(accts.first(where: { ($0["name"] as? String) == "bob" }))
        XCTAssertEqual(bobInfo["invalid"] as? Bool, false, "1st failure must NOT mark invalid")
        XCTAssertEqual(bobInfo["verify_failures"] as? Int, 1)
        XCTAssertEqual(bobInfo["verify_failed_at"] as? String, ISODateCoding.format(now))

        let statusText = harness.runCLI(["status"], now: now)
        XCTAssertEqual(statusText.exitCode, 0)
        XCTAssertTrue(statusText.stdout.contains("verify_failures=1"), "status text: \(statusText.stdout)")

        // With 1 failure (< 2), `need` MUST still consider bob selectable
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "\(stateAfter.gen)"], now: now).exitCode, 0)
        let needRes = harness.runCLI(["need", "gemini"], now: now)
        XCTAssertEqual(needRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "switch bob \(stateAfter.gen)")
    }

    func testC44_PostSwitchVerifyFailsFirstThenRetrySucceedsExit0AndResetsFailures() throws {
        let harness = try TestHarness(name: "r3-c44")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let fakePass = try makeFakeUsagePassScript(in: harness.rootDir)
        try setupAliceAndBob(harness, now: now, fakePassBin: fakePass)

        // First fail once so bob has verify_failures == 1
        let alwaysFail = try makeExecutableScript(
            in: harness.rootDir,
            name: "always-auth-fail.sh",
            body: "#!/bin/sh\necho 'Authentication required' >&2\nexit 1\n"
        )
        XCTAssertEqual(
            harness.runCLI(["use", "bob", "--agy-bin", alwaysFail.path, "--verify-retry-delay", "10ms"], now: now).exitCode,
            13
        )

        // Now fake agy fails attempt 1, succeeds attempt 2
        let countFile = harness.rootDir.appendingPathComponent("c44-count")
        let failThenPass = try makeExecutableScript(
            in: harness.rootDir,
            name: "fail-then-pass.py",
            body: """
            #!/usr/bin/env python3
            import sys
            from pathlib import Path
            p = Path(\(String(reflecting: countFile.path)))
            n = int(p.read_text().strip()) if p.exists() else 0
            n += 1
            p.write_text(str(n))
            if n == 1:
                sys.stderr.write("Authentication required\\n")
                sys.exit(1)
            sys.stdout.write("Gemini Models\\tWeekly Limit Remaining\\t90%\\t2026-11-25T00:00:00Z\\n")
            sys.exit(0)
            """
        )

        let store = harness.makeStore()
        let genBefore = try store.loadState().gen
        let res = harness.runCLI([
            "use", "bob",
            "--agy-bin", failThenPass.path,
            "--verify-retry-delay", "30ms"
        ], now: now)

        XCTAssertEqual(res.exitCode, 0, "C44: retry pass must return 0, stderr: \(res.stderr)")
        XCTAssertEqual(try String(contentsOf: countFile).trimmingCharacters(in: .whitespacesAndNewlines), "2")
        let stateAfter = try store.loadState()
        XCTAssertEqual(stateAfter.active, "bob")
        XCTAssertEqual(stateAfter.gen, genBefore + 1, "C44: no rollback, gen +1 only")
        XCTAssertEqual(harness.readLiveSlot(), harness.readBackupSlot(account: "bob"))

        // Successful verification resets verify_failures to 0
        let statusJSON = harness.runCLI(["status", "--json"], now: now)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusJSON.stdout.utf8)) as? [String: Any])
        let accts = try XCTUnwrap(obj["accounts"] as? [[String: Any]])
        let bobInfo = try XCTUnwrap(accts.first(where: { ($0["name"] as? String) == "bob" }))
        XCTAssertEqual(bobInfo["verify_failures"] as? Int, 0)
        XCTAssertNil(bobInfo["verify_failed_at"])
        XCTAssertEqual(bobInfo["invalid"] as? Bool, false)
    }

    func testC45_TwoConsecutiveFailedSwitchesMarkInvalidAndNeedSkipsAndSaveResets() throws {
        let harness = try TestHarness(name: "r3-c45")
        defer { harness.cleanup() }

        let t1 = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let t2 = ISODateCoding.parse("2026-11-22T03:05:00Z")!
        let fakePass = try makeFakeUsagePassScript(in: harness.rootDir)
        try setupAliceAndBob(harness, now: t1, fakePassBin: fakePass)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: t1).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["use", "alice", "--agy-bin", fakePass.path], now: t1).exitCode, 0)
        // active = alice, accounts = alice, bob, carol

        let alwaysAuthFail = try makeExecutableScript(
            in: harness.rootDir,
            name: "c45-fail.sh",
            body: "#!/bin/sh\necho 'Authentication required' >&2\nexit 1\n"
        )

        // Exhaust alice so switch-for targets bob (alphabetically first after alice)
        let store = harness.makeStore()
        let gen0 = try store.loadState().gen
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "\(gen0)", "--until", "2026-11-22T08:00:00Z"], now: t1).exitCode, 0)

        // Switch #1: switch-for -> tries bob -> fails twice -> rollback to alice, exit 13, verify_failures=1, invalid=false
        let sf1 = harness.runCLI(["switch-for", "gemini", "--from-gen", "\(gen0)", "--agy-bin", alwaysAuthFail.path, "--verify-retry-delay", "10ms"], now: t1)
        XCTAssertEqual(sf1.exitCode, 13, "stderr: \(sf1.stderr)")
        let gen1 = try store.loadState().gen
        XCTAssertEqual(gen1, gen0 + 2)

        // After 1st failure, `need` still picks bob
        XCTAssertEqual(harness.runCLI(["need", "gemini"], now: t1).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "switch bob \(gen1)")

        // Switch #2: switch-for -> tries bob again -> fails twice -> rollback to alice, exit 13, verify_failures=2 -> INVALID!
        let sf2 = harness.runCLI(["switch-for", "gemini", "--from-gen", "\(gen1)", "--agy-bin", alwaysAuthFail.path, "--verify-retry-delay", "10ms"], now: t2)
        XCTAssertEqual(sf2.exitCode, 13, "stderr: \(sf2.stderr)")
        XCTAssertTrue(sf2.stderr.contains("save"), "2nd failure stderr should prompt user to re-login and save; got: \(sf2.stderr)")
        let gen2 = try store.loadState().gen
        XCTAssertEqual(gen2, gen1 + 2)

        // status --json shows bob invalid=true, verify_failures=2, verify_failed_at=t2
        let statusJSON = harness.runCLI(["status", "--json"], now: t2)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusJSON.stdout.utf8)) as? [String: Any])
        let accts = try XCTUnwrap(obj["accounts"] as? [[String: Any]])
        let bobInfo = try XCTUnwrap(accts.first(where: { ($0["name"] as? String) == "bob" }))
        XCTAssertEqual(bobInfo["invalid"] as? Bool, true, "C45: 2 consecutive failures must show invalid=true")
        XCTAssertEqual(bobInfo["verify_failures"] as? Int, 2)
        XCTAssertEqual(bobInfo["verify_failed_at"] as? String, ISODateCoding.format(t2))

        // `need gemini` MUST skip invalid bob and pick carol!
        XCTAssertEqual(harness.runCLI(["need", "gemini"], now: t2).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "switch carol \(gen2)")

        // If carol is also exhausted, `need` returns `none 2026-11-22T08:00:00Z` (not bob!)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "carol", "--gen", "\(gen2)", "--until", "2026-11-22T09:00:00Z"], now: t2).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["need", "gemini"], now: t2).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "none 2026-11-22T08:00:00Z")

        // `save bob` clears verify_failures and restores invalid=false
        try harness.writeLiveCredential(token: "tok-bob-relogged")
        XCTAssertEqual(harness.runCLI(["save", "bob"], now: t2).exitCode, 0)
        let statusAfterSave = harness.runCLI(["status", "--json"], now: t2)
        let objAfterSave = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusAfterSave.stdout.utf8)) as? [String: Any])
        let acctsAfterSave = try XCTUnwrap(objAfterSave["accounts"] as? [[String: Any]])
        let bobAfterSave = try XCTUnwrap(acctsAfterSave.first(where: { ($0["name"] as? String) == "bob" }))
        XCTAssertEqual(bobAfterSave["invalid"] as? Bool, false)
        XCTAssertEqual(bobAfterSave["verify_failures"] as? Int, 0)
        XCTAssertNil(bobAfterSave["verify_failed_at"])

        // Also test resetting invalid (>=2 failures) via a successful manual `use bob` verification
        XCTAssertEqual(harness.runCLI(["use", "alice", "--agy-bin", fakePass.path], now: t2).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["use", "bob", "--agy-bin", alwaysAuthFail.path, "--verify-retry-delay", "10ms"], now: t2).exitCode, 13)
        XCTAssertEqual(harness.runCLI(["use", "bob", "--agy-bin", alwaysAuthFail.path, "--verify-retry-delay", "10ms"], now: t2).exitCode, 13)
        XCTAssertEqual(try store.loadState().isEffectivelyInvalid("bob"), true)
        XCTAssertEqual(harness.runCLI(["use", "bob", "--agy-bin", fakePass.path], now: t2).exitCode, 0)
        XCTAssertEqual(try store.loadState().isEffectivelyInvalid("bob"), false)
        XCTAssertEqual(try store.loadState().verifyFailureCount(for: "bob"), 0)
    }

    func testC46_PostSwitchVerifyIndeterminateExit0WithWarningNoRollback() throws {
        let harness = try TestHarness(name: "r3-c46")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let fakePass = try makeFakeUsagePassScript(in: harness.rootDir)
        try setupAliceAndBob(harness, now: now, fakePassBin: fakePass)
        let store = harness.makeStore()

        // Subcase A: non-zero exit with generic/timeout error -> indeterminate -> exit 0, warning, no rollback, NO retry (1 call)
        let countA = harness.rootDir.appendingPathComponent("c46-a-count")
        let fakeTimeout = try makeExecutableScript(
            in: harness.rootDir,
            name: "c46-timeout.py",
            body: """
            #!/usr/bin/env python3
            import sys
            from pathlib import Path
            p = Path(\(String(reflecting: countA.path)))
            p.write_text(str((int(p.read_text()) if p.exists() else 0) + 1))
            sys.stderr.write("context deadline exceeded (timeout)\\n")
            sys.exit(124)
            """
        )
        let genA = try store.loadState().gen
        let resA = harness.runCLI(["use", "bob", "--agy-bin", fakeTimeout.path, "--verify-retry-delay", "10ms"], now: now)
        XCTAssertEqual(resA.exitCode, 0, "stderr: \(resA.stderr)")
        XCTAssertTrue(resA.stderr.contains("切換完成但無法驗證登入"), "stderr: \(resA.stderr)")
        XCTAssertEqual(try store.loadState().active, "bob")
        XCTAssertEqual(try store.loadState().gen, genA + 1)
        XCTAssertEqual(try String(contentsOf: countA), "1", "indeterminate must not retry")

        // Subcase B: exit 0 but stdout has NO /usage quota rows -> indeterminate -> exit 0, warning, no rollback
        let fakeNoRows = try makeExecutableScript(
            in: harness.rootDir,
            name: "c46-norows.sh",
            body: "#!/bin/sh\necho 'not a usage table'\nexit 0\n"
        )
        let genB = try store.loadState().gen
        let resB = harness.runCLI(["use", "alice", "--agy-bin", fakeNoRows.path], now: now)
        XCTAssertEqual(resB.exitCode, 0, "stderr: \(resB.stderr)")
        XCTAssertTrue(resB.stderr.contains("切換完成但無法驗證登入"), "stderr: \(resB.stderr)")
        XCTAssertEqual(try store.loadState().active, "alice")
        XCTAssertEqual(try store.loadState().gen, genB + 1)

        // Subcase C: missing agy binary -> indeterminate -> exit 0, warning, no rollback
        let genC = try store.loadState().gen
        let resC = harness.runCLI(["use", "bob", "--agy-bin", "/nonexistent/fake-agy-binary"], now: now)
        XCTAssertEqual(resC.exitCode, 0, "stderr: \(resC.stderr)")
        XCTAssertTrue(resC.stderr.contains("切換完成但無法驗證登入"), "stderr: \(resC.stderr)")
        XCTAssertEqual(try store.loadState().active, "bob")
        XCTAssertEqual(try store.loadState().gen, genC + 1)

        // Subcase D: Attempt 1 auth failure, Attempt 2 network error -> indeterminate -> exit 0, warning, no rollback
        let countD = harness.rootDir.appendingPathComponent("c46-d-count")
        let authThenNet = try makeExecutableScript(
            in: harness.rootDir,
            name: "c46-auth-then-net.py",
            body: """
            #!/usr/bin/env python3
            import sys
            from pathlib import Path
            p = Path(\(String(reflecting: countD.path)))
            n = (int(p.read_text()) if p.exists() else 0) + 1
            p.write_text(str(n))
            if n == 1:
                sys.stderr.write("Authentication required\\n")
                sys.exit(1)
            sys.stderr.write("dial tcp: network unreachable\\n")
            sys.exit(1)
            """
        )
        let genD = try store.loadState().gen
        let resD = harness.runCLI(["use", "alice", "--agy-bin", authThenNet.path, "--verify-retry-delay", "10ms"], now: now)
        XCTAssertEqual(resD.exitCode, 0, "stderr: \(resD.stderr)")
        XCTAssertTrue(resD.stderr.contains("切換完成但無法驗證登入"), "stderr: \(resD.stderr)")
        XCTAssertEqual(try store.loadState().active, "alice")
        XCTAssertEqual(try store.loadState().gen, genD + 1)
        XCTAssertEqual(try String(contentsOf: countD), "2")

        // Subcase E: actual hanging fake agy killed on wall-clock verifyTimeoutSeconds -> indeterminate -> exit 0, warning, child reaped
        let hangPidFile = harness.rootDir.appendingPathComponent("c46-hang.pid")
        let fakeHang = try makeExecutableScript(
            in: harness.rootDir,
            name: "c46-hang.sh",
            body: """
            #!/bin/sh
            if [ "${C46_WARMUP:-}" = "1" ]; then exit 0; fi
            printf '%s\\n' "$$" > "\(hangPidFile.path).tmp" && /bin/mv -f "\(hangPidFile.path).tmp" "\(hangPidFile.path)"
            exec /bin/sleep 30
            """
        )
        defer {
            if let text = try? String(contentsOf: hangPidFile, encoding: .utf8),
               let leakedPID = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               leakedPID > 0 {
                _ = Darwin.kill(leakedPID, SIGKILL)
                var st: Int32 = 0
                _ = Darwin.waitpid(leakedPID, &st, WNOHANG)
            }
        }
        // Pre-exec once so macOS first-exec verification finishes before verifyTimeoutSeconds starts.
        let warmupRes = try runProcess(
            executable: fakeHang,
            arguments: [],
            environment: ["C46_WARMUP": "1"]
        )
        XCTAssertEqual(warmupRes.exitCode, 0, "warmup stderr: \(warmupRes.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: hangPidFile.path))

        try harness.writeInject(InjectConfig(verifyTimeoutSeconds: 2.5))
        defer { harness.clearInject() }
        let genE = try store.loadState().gen
        let resE = harness.runCLI(["use", "bob", "--agy-bin", fakeHang.path], now: now)
        XCTAssertEqual(resE.exitCode, 0, "stderr: \(resE.stderr)")
        XCTAssertTrue(resE.stderr.contains("切換完成但無法驗證登入"), "stderr: \(resE.stderr)")
        XCTAssertEqual(try store.loadState().active, "bob")
        XCTAssertEqual(try store.loadState().gen, genE + 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hangPidFile.path), "hanging verifier should have started")
        let hangPID = try XCTUnwrap(Int32(try String(contentsOf: hangPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThan(hangPID, 0)
        XCTAssertEqual(Darwin.kill(hangPID, 0), -1, "timed-out verifier child must be killed and reaped")
        XCTAssertEqual(errno, ESRCH)
    }

    func testC47_PostSwitchRollbackReadbackMismatchExit7PreservesJournal() throws {
        let harness = try TestHarness(name: "r3-c47")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let fakePass = try makeFakeUsagePassScript(in: harness.rootDir)
        try setupAliceAndBob(harness, now: now, fakePassBin: fakePass)
        let store = harness.makeStore()

        // Fake agy fails auth twice AND on the 2nd failure injects live_readback_mismatch=true so rollback readback mismatches!
        let countFile = harness.rootDir.appendingPathComponent("c47-count")
        let failAndInjectMismatch = try makeExecutableScript(
            in: harness.rootDir,
            name: "c47-fail-inject.py",
            body: """
            #!/usr/bin/env python3
            import json, sys
            from pathlib import Path
            p = Path(\(String(reflecting: countFile.path)))
            n = (int(p.read_text()) if p.exists() else 0) + 1
            p.write_text(str(n))
            if n >= 2:
                Path(\(String(reflecting: harness.injectURL.path))).write_text(json.dumps({"live_readback_mismatch": True}))
            sys.stderr.write("Authentication required\\n")
            sys.exit(1)
            """
        )

        let res = harness.runCLI([
            "use", "bob",
            "--agy-bin", failAndInjectMismatch.path,
            "--verify-retry-delay", "10ms"
        ], now: now)

        XCTAssertEqual(res.exitCode, AgySwapExitCode.liveWriteFailed, "C47: rollback readback mismatch must return 7, stderr: \(res.stderr)")
        XCTAssertTrue(store.journalExists(), "C47: journal.json MUST be preserved when rollback readback mismatches")
        XCTAssertFalse(store.switchingExists(), "switching marker must still be cleaned up")

        let journal = try XCTUnwrap(try store.loadJournal())
        XCTAssertEqual(journal.from, "bob")
        XCTAssertEqual(journal.to, "alice")

        // Next `status` recovers journal cleanly once injection is cleared
        harness.clearInject()
        let statusAfter = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(statusAfter.exitCode, 0)
        XCTAssertFalse(store.journalExists(), "journal should be recovered on next status")
        XCTAssertEqual(try store.loadState().active, "alice")

        // Subcase B: static `live_rollback_readback_mismatch: true` also triggers exit 7 & preserves journal
        let alwaysFail = try makeExecutableScript(
            in: harness.rootDir,
            name: "c47-always-fail.sh",
            body: "#!/bin/sh\necho 'Authentication required' >&2\nexit 1\n"
        )
        try harness.writeInject(InjectConfig(liveRollbackReadbackMismatch: true))
        let resStatic = harness.runCLI([
            "use", "bob",
            "--agy-bin", alwaysFail.path,
            "--verify-retry-delay", "10ms"
        ], now: now)
        XCTAssertEqual(resStatic.exitCode, AgySwapExitCode.liveWriteFailed, "stderr: \(resStatic.stderr)")
        XCTAssertTrue(store.journalExists(), "journal must be preserved on rollback readback mismatch")
        harness.clearInject()
    }

    func testC48_UseNoVerifyDoesNotLaunchAgyAndFlagAndLegacyStateGuards() throws {
        let harness = try TestHarness(name: "r3-c48")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let fakePass = try makeFakeUsagePassScript(in: harness.rootDir)
        try setupAliceAndBob(harness, now: now, fakePassBin: fakePass)

        let ranMarker = harness.rootDir.appendingPathComponent("c48-agy-ran")
        let trapAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "c48-trap-agy.sh",
            body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\nexit 1\n"
        )

        let store = harness.makeStore()
        let genBefore = try store.loadState().gen
        let res = harness.runCLI(["use", "bob", "--no-verify", "--agy-bin", trapAgy.path], now: now)
        XCTAssertEqual(res.exitCode, 0, "stderr: \(res.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path), "C48: --no-verify must NOT start agy")
        XCTAssertFalse(res.stderr.contains("無法驗證登入"), "stderr: \(res.stderr)")
        XCTAssertEqual(try store.loadState().active, "bob")
        XCTAssertEqual(try store.loadState().gen, genBefore + 1)

        // switch-for MUST reject --no-verify (exit 2)
        let sfNoVerify = harness.runCLI(["switch-for", "gemini", "--from-gen", "\(genBefore + 1)", "--no-verify"], now: now)
        XCTAssertEqual(sfNoVerify.exitCode, AgySwapExitCode.invalidArguments)

        // Production build rejects --verify-retry-delay (exit 2), accepts `use <acct> --no-verify`
        let prodRetryDelay = harness.runCLI(
            ["use", "bob", "--verify-retry-delay", "1s"],
            buildMode: .production,
            includeTestDirFlag: false,
            now: now
        )
        XCTAssertEqual(prodRetryDelay.exitCode, AgySwapExitCode.invalidArguments)
        XCTAssertNoThrow(try CLIParser.parse(arguments: ["use", "bob", "--no-verify"], buildMode: .production))

        // Legacy state.json without verify_failures field must decode cleanly
        let legacyJSON = """
        {
          "active": "bob",
          "exhausted": {},
          "gen": 4,
          "invalid_accounts": [],
          "last_switch": "2026-11-22T03:00:00Z",
          "mismatch": false
        }
        """
        try Data(legacyJSON.utf8).write(to: store.stateFileURL)
        let loaded = try store.loadState()
        XCTAssertEqual(loaded.active, "bob")
        XCTAssertEqual(loaded.gen, 4)
        let statusLegacy = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(statusLegacy.exitCode, 0, "stderr: \(statusLegacy.stderr)")
    }

    func testCLI_EndToEnd_VerifyPassFailAndNoVerify() throws {
        let swapTestBin = try binaryURL(named: "agy-swap-test")
        let prodBin = try binaryURL(named: "agy-swap")
        let harness = try TestHarness(name: "r3-cli-e2e")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-22T03:00:00Z")!
        let fakePass = try makeFakeUsagePassScript(in: harness.rootDir)
        try setupAliceAndBob(harness, now: now, fakePassBin: fakePass)

        // Production binary rejects --verify-retry-delay with exit 2
        let prodGuard = try runProcess(
            executable: prodBin,
            arguments: ["use", "bob", "--verify-retry-delay", "1s"]
        )
        XCTAssertEqual(prodGuard.exitCode, 2)

        // CLI C43: agy-swap-test use bob with failing fake agy -> exit 13
        let fakeFail = try makeExecutableScript(
            in: harness.rootDir,
            name: "cli-auth-fail.sh",
            body: "#!/bin/sh\necho 'Authentication required' >&2\nexit 1\n"
        )
        let cliFail = try runProcess(
            executable: swapTestBin,
            arguments: [
                "use", "bob",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", fakeFail.path,
                "--verify-retry-delay", "20ms"
            ],
            environment: ["AGY_SWAP_TEST_NOW": "2026-11-22T03:10:00Z"]
        )
        XCTAssertEqual(cliFail.exitCode, 13, "CLI C43 stderr: \(cliFail.stderr)")
        XCTAssertTrue(cliFail.stderr.contains("已回切 alice"))

        // CLI C48: agy-swap-test use bob --no-verify -> exit 0
        let cliNoVerify = try runProcess(
            executable: swapTestBin,
            arguments: [
                "use", "bob",
                "--no-verify",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", fakeFail.path
            ],
            environment: ["AGY_SWAP_TEST_NOW": "2026-11-22T03:11:00Z"]
        )
        XCTAssertEqual(cliNoVerify.exitCode, 0, "CLI C48 stderr: \(cliNoVerify.stderr)")
    }
}
