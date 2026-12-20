import Darwin
import Foundation
import XCTest
@testable import AgySwapCore

final class Spec49To411Tests: XCTestCase {
    private func binaryURL(named name: String) throws -> URL {
        let bundleDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        XCTFail("Built binary '\(name)' not found next to test bundle at \(bundleDir.path)；請先 build 該產品再跑測試（找不到不准略過）")
        throw NSError(domain: "Spec49To411Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing built binary \(name)"])
    }

    private func makeExecutableScript(in dir: URL, name: String, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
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

    private func setupAliceAndBob(_ harness: TestHarness, now: Date) throws {
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-bob")
        XCTAssertEqual(harness.runCLI(["save", "bob"], now: now).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["use", "alice"], now: now).exitCode, 0)
        // active = alice, gen = 3, live = tok-alice
    }

    // MARK: - G1: run --foreground parsing & optional --an-file

    func testRunForegroundParsingAndOptionalAnFile() throws {
        let harness = try TestHarness(name: "fg-parse")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        // --foreground without --an-file succeeds
        let fgNoAn = harness.runCLI([
            "run", "--foreground",
            "--agy-bin", "/usr/bin/true",
            "--"
        ], now: now)
        XCTAssertEqual(fgNoAn.exitCode, 0, "stderr: \(fgNoAn.stderr)")

        // --foreground WITH --an-file also succeeds and writes live_matches + gen
        let anFile = harness.rootDir.appendingPathComponent("fg.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())
        let fgWithAn = harness.runCLI([
            "run", "--foreground",
            "--an-file", anFile.path,
            "--agy-bin", "/usr/bin/true",
            "--"
        ], now: now)
        XCTAssertEqual(fgWithAn.exitCode, 0, "stderr: \(fgWithAn.stderr)")
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "alice 3\n")

        // Without --foreground, omitting --an-file MUST fail with exit 2
        let noFgNoAn = harness.runCLI([
            "run",
            "--agy-bin", "/usr/bin/true",
            "--"
        ], now: now)
        XCTAssertEqual(noFgNoAn.exitCode, AgySwapExitCode.invalidArguments)

        // Explicit empty --an-file MUST fail with exit 2 even with --foreground
        let fgEmptyAn = harness.runCLI([
            "run", "--foreground",
            "--an-file", "",
            "--agy-bin", "/usr/bin/true",
            "--"
        ], now: now)
        XCTAssertEqual(fgEmptyAn.exitCode, AgySwapExitCode.invalidArguments)

        // Test build missing --agy-bin with --foreground MUST fail with exit 2
        let fgMissingBin = harness.runCLI(["run", "--foreground", "--"], now: now)
        XCTAssertEqual(fgMissingBin.exitCode, AgySwapExitCode.invalidArguments)

        // Production build rejects --agy-bin and --test-dir even with --foreground
        let prodFgBin = harness.runCLI(
            ["run", "--foreground", "--agy-bin", "/usr/bin/true", "--"],
            buildMode: .production,
            includeTestDirFlag: false,
            now: now
        )
        XCTAssertEqual(prodFgBin.exitCode, AgySwapExitCode.invalidArguments)

        let prodFgTestDir = harness.runCLI(
            ["run", "--foreground", "--test-dir", harness.rootDir.path, "--"],
            buildMode: .production,
            includeTestDirFlag: false,
            now: now
        )
        XCTAssertEqual(prodFgTestDir.exitCode, AgySwapExitCode.invalidArguments)
    }

    // MARK: - G4 / C39: --an-file writes live_matches (or unknown <gen>)

    func testRunAnFileWritesLiveMatchesOrUnknown_C39() throws {
        let harness = try TestHarness(name: "an-live-matches")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        let anFile = harness.rootDir.appendingPathComponent("caller.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // 0 accounts -> unknown 0
        let r0 = harness.runCLI([
            "run", "--an-file", anFile.path, "--agy-bin", "/usr/bin/true", "--"
        ], now: now)
        XCTAssertEqual(r0.exitCode, 0)
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "unknown 0\n")

        try setupAliceAndBob(harness, now: now)

        // Live matches active (alice) -> alice 3
        let rAlice = harness.runCLI([
            "run", "--an-file", anFile.path, "--agy-bin", "/usr/bin/true", "--"
        ], now: now)
        XCTAssertEqual(rAlice.exitCode, 0)
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "alice 3\n")

        // C39 Case 1: active=alice, live keychain actually holds bob -> bob 3
        let bobBackup = try XCTUnwrap(harness.readBackupSlot(account: "bob"))
        try harness.writeLiveSlot(bobBackup)
        let rBob = harness.runCLI([
            "run", "--an-file", anFile.path, "--agy-bin", "/usr/bin/true", "--"
        ], now: now)
        XCTAssertEqual(rBob.exitCode, 0)
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "bob 3\n")

        // C39 Case 2: live keychain matches NO backup -> unknown 3
        try harness.writeLiveCredential(token: "tok-stranger")
        let rUnknown = harness.runCLI([
            "run", "--an-file", anFile.path, "--agy-bin", "/usr/bin/true", "--"
        ], now: now)
        XCTAssertEqual(rUnknown.exitCode, 0)
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "unknown 3\n")
    }

    // MARK: - G3 / C36: run --expect-account checks live_matches, exits 12 on mismatch

    func testRunExpectAccountChecksLiveMatchesAndReturns12_C36() throws {
        let harness = try TestHarness(name: "expect-account")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        let ranMarker = harness.rootDir.appendingPathComponent("child-ran")
        let fakeScript = try makeExecutableScript(
            in: harness.rootDir,
            name: "mark-ran.sh",
            body: "#!/bin/sh\necho ran > \"\(ranMarker.path)\"\n"
        )
        let anFile = harness.rootDir.appendingPathComponent("caller.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        // Expect bob while live=alice -> exit 12, stderr exact message, child NOT launched
        let mismatch1 = harness.runCLI([
            "run", "--an-file", anFile.path,
            "--expect-account", "bob",
            "--agy-bin", fakeScript.path,
            "--"
        ], now: now)
        XCTAssertEqual(mismatch1.exitCode, 12, "stderr: \(mismatch1.stderr)")
        XCTAssertTrue(mismatch1.stderr.contains("現用帳號是 alice，不是 bob"), "stderr was: \(mismatch1.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path))

        // Expect alice while live=alice -> exit 0, child launched
        let match1 = harness.runCLI([
            "run", "--an-file", anFile.path,
            "--expect-account=alice",
            "--agy-bin", fakeScript.path,
            "--"
        ], now: now)
        XCTAssertEqual(match1.exitCode, 0, "stderr: \(match1.stderr)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ranMarker.path))
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "alice 3\n")
        try FileManager.default.removeItem(at: ranMarker)

        // 4.11: --expect-account compares live_matches, NOT state.active!
        // active is still alice, but live slot is now bob
        let bobBackup = try XCTUnwrap(harness.readBackupSlot(account: "bob"))
        try harness.writeLiveSlot(bobBackup)

        let mismatchActive = harness.runCLI([
            "run", "--an-file", anFile.path,
            "--expect-account", "alice",
            "--agy-bin", fakeScript.path,
            "--"
        ], now: now)
        XCTAssertEqual(mismatchActive.exitCode, 12)
        XCTAssertTrue(mismatchActive.stderr.contains("現用帳號是 bob，不是 alice"), "stderr was: \(mismatchActive.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path))

        let matchLive = harness.runCLI([
            "run", "--an-file", anFile.path,
            "--expect-account", "bob",
            "--agy-bin", fakeScript.path,
            "--"
        ], now: now)
        XCTAssertEqual(matchLive.exitCode, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ranMarker.path))
        try FileManager.default.removeItem(at: ranMarker)

        // Live matches no backup -> exit 12 with "unknown"
        try harness.writeLiveCredential(token: "tok-alien")
        let mismatchUnknown = harness.runCLI([
            "run", "--an-file", anFile.path,
            "--expect-account", "alice",
            "--agy-bin", fakeScript.path,
            "--"
        ], now: now)
        XCTAssertEqual(mismatchUnknown.exitCode, 12)
        XCTAssertTrue(mismatchUnknown.stderr.contains("現用帳號是 unknown，不是 alice"), "stderr was: \(mismatchUnknown.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path))

        // Invalid account name for --expect-account -> exit 2
        let invalidExpect = harness.runCLI([
            "run", "--an-file", anFile.path,
            "--expect-account", "bad/name",
            "--agy-bin", fakeScript.path,
            "--"
        ], now: now)
        XCTAssertEqual(invalidExpect.exitCode, AgySwapExitCode.invalidArguments)
    }

    // MARK: - G6: need & switch-for when live matches different backup than active

    func testNeedAndSwitchForMismatchWhenLiveDiffersFromActive() throws {
        let harness = try TestHarness(name: "live-ne-active")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        // active=alice, live=bob
        let bobBackup = try XCTUnwrap(harness.readBackupSlot(account: "bob"))
        try harness.writeLiveSlot(bobBackup)

        let needRes = harness.runCLI(["need", "gemini"], now: now)
        XCTAssertEqual(needRes.exitCode, 0)
        XCTAssertEqual(needRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "mismatch 3")

        // Even when bob is marked exhausted while active alice is NOT exhausted,
        // switch-for MUST return 6 (identityMismatch), NOT 0 (already-ok)!
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "bob", "--gen", "3"], now: now).exitCode, 0)
        let swRes = harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now)
        XCTAssertEqual(swRes.exitCode, AgySwapExitCode.identityMismatch)
    }

    // MARK: - G5 / G7 / C40: residual journal.json recovered by status, need, and run

    func testResidualJournalRecoveredByStatus_C40() throws {
        let harness = try TestHarness(name: "c40-status")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        // Write minimal 4-field journal.json (spec 4.7, no `command` key) and NO `switching` marker
        let store = harness.makeStore()
        let minimalJournal = #"{"from":"alice","to":"bob","gen":3,"started_at":"2026-11-21T00:00:00Z"}"#
        try Data(minimalJournal.utf8).write(to: store.journalFileURL)
        try harness.writeLiveCredential(token: "tok-bob")
        XCTAssertFalse(store.switchingExists())

        let statusRes = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(statusRes.exitCode, 0, "stderr: \(statusRes.stderr)")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusRes.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(obj["active"] as? String, "bob")
        XCTAssertEqual(obj["gen"] as? Int, 4)
        XCTAssertEqual(obj["live_matches"] as? String, "bob")
        XCTAssertEqual(obj["switching"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalFileURL.path))
        XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\trecovered") }))
    }

    func testResidualJournalRecoveredByNeedAndRun_411() throws {
        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!

        // Subcase 1: `need` recovers residual journal.json
        do {
            let harness = try TestHarness(name: "c40-need")
            defer { harness.cleanup() }
            try setupAliceAndBob(harness, now: now)
            let store = harness.makeStore()
            let minimalJournal = #"{"from":"alice","to":"bob","gen":3,"started_at":"2026-11-21T00:00:00Z"}"#
            try Data(minimalJournal.utf8).write(to: store.journalFileURL)
            try harness.writeLiveCredential(token: "tok-bob")

            let needRes = harness.runCLI(["need", "gemini"], now: now)
            XCTAssertEqual(needRes.exitCode, 0, "stderr: \(needRes.stderr)")
            XCTAssertEqual(needRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "ok bob 4")
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalFileURL.path))
            XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\trecovered") }))
        }

        // Subcase 2: `run` recovers residual journal.json BEFORE spawn.lock
        do {
            let harness = try TestHarness(name: "c40-run")
            defer { harness.cleanup() }
            try setupAliceAndBob(harness, now: now)
            let store = harness.makeStore()
            let minimalJournal = #"{"from":"alice","to":"bob","gen":3,"started_at":"2026-11-21T00:00:00Z"}"#
            try Data(minimalJournal.utf8).write(to: store.journalFileURL)
            try harness.writeLiveCredential(token: "tok-bob")

            let anFile = harness.rootDir.appendingPathComponent("run.an")
            FileManager.default.createFile(atPath: anFile.path, contents: Data())
            let runRes = harness.runCLI([
                "run", "--an-file", anFile.path, "--agy-bin", "/usr/bin/true", "--"
            ], now: now)
            XCTAssertEqual(runRes.exitCode, 0, "stderr: \(runRes.stderr)")
            XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "bob 4\n")
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalFileURL.path))
            XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\trecovered") }))
        }

        // Subcase 3: When lock IS held (active switch), status & need do NOT fail with exit 3 and preserve journal.json
        do {
            let harness = try TestHarness(name: "c40-lock-held")
            defer { harness.cleanup() }
            try setupAliceAndBob(harness, now: now)
            let store = harness.makeStore()
            let lockMgr = LockManager(stateStore: store)
            let heldLock = try lockMgr.acquireStateLock(timeout: 2.0)
            defer { heldLock.release() }

            try store.saveSwitching(SwitchingMarker(target: "bob", startedAt: ISODateCoding.format(now), pid: getpid()))
            try store.saveJournal(JournalEntry(
                from: "alice", to: "bob", gen: 3, pool: "gemini", command: "switch-for", startedAt: ISODateCoding.format(now)
            ))

            let statusRes = harness.runCLI(["status", "--json", "--lock-wait", "100ms"], now: now)
            XCTAssertEqual(statusRes.exitCode, 0)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusRes.stdout.utf8)) as? [String: Any])
            XCTAssertEqual(obj["switching"] as? Bool, true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.journalFileURL.path))

            let needRes = harness.runCLI(["need", "gemini", "--lock-wait", "100ms"], now: now)
            XCTAssertEqual(needRes.exitCode, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.journalFileURL.path))
        }
    }

    func testStatusLiveMatchesActualBackupWhenMismatchFlagSet() throws {
        let harness = try TestHarness(name: "status-mismatch-live")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: now).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["use", "alice"], now: now).exitCode, 0)

        // Journal alice -> carol, but live actually equals bob -> recovery sets mismatch=true
        let store = harness.makeStore()
        let minimalJournal = #"{"from":"alice","to":"carol","gen":5,"started_at":"2026-11-21T00:00:00Z"}"#
        try Data(minimalJournal.utf8).write(to: store.journalFileURL)
        try harness.writeLiveCredential(token: "tok-bob")

        let statusRes = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(statusRes.exitCode, 0)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(statusRes.stdout.utf8)) as? [String: Any])
        // status live_matches reports the actual matching backup ("bob"), while switch-for stays blocked (exit 6)
        XCTAssertEqual(obj["live_matches"] as? String, "bob")
        XCTAssertTrue(try store.loadState().mismatch)
        XCTAssertEqual(harness.runCLI(["switch-for", "gemini", "--from-gen", "5"], now: now).exitCode, AgySwapExitCode.identityMismatch)
    }

    // MARK: - CLI Subprocess Tests: C36, C37, C38, C18/C28

    func testCLIForegroundProcessGroupAndSpawnLockWait_C37() throws {
        let swapTestBin = try binaryURL(named: "agy-swap-test")
        let harness = try TestHarness(name: "cli-c37")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        let pgidScript = try makeExecutableScript(
            in: harness.rootDir,
            name: "print-pgid.py",
            body: "#!/usr/bin/env python3\nimport os\nprint(f'CHILD {os.getpid()} {os.getpgrp()}', flush=True)\n"
        )
        // Use a Python wrapper as caller so the caller's process group is inherited directly
        // (Foundation.Process sets POSIX_SPAWN_SETPGROUP on its immediate child).
        let callerWrapper = try makeExecutableScript(
            in: harness.rootDir,
            name: "caller-wrap.py",
            body: """
            #!/usr/bin/env python3
            import os, subprocess, sys
            print(f'CALLER {os.getpid()} {os.getpgrp()}', flush=True)
            r = subprocess.run(sys.argv[1:])
            sys.exit(r.returncode)
            """
        )

        // 1) --foreground keeps caller's process group (child_pgid == caller_pgid, != child_pid)
        let fgRes = try runProcess(
            executable: callerWrapper,
            arguments: [
                swapTestBin.path,
                "run", "--foreground",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", pgidScript.path,
                "--"
            ]
        )
        XCTAssertEqual(fgRes.exitCode, 0, "stderr: \(fgRes.stderr)")
        let fgLines = fgRes.stdout.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(fgLines.count, 2, "stdout: \(fgRes.stdout)")
        if fgLines.count == 2 {
            let callerCols = fgLines[0].split(separator: " ")
            let childCols = fgLines[1].split(separator: " ")
            XCTAssertEqual(callerCols.count, 3)
            XCTAssertEqual(childCols.count, 3)
            if callerCols.count == 3 && childCols.count == 3 {
                let callerPgid = Int32(callerCols[2])
                let childPid = Int32(childCols[1])
                let childPgid = Int32(childCols[2])
                XCTAssertEqual(childPgid, callerPgid, "foreground child must inherit caller pgid")
                XCTAssertNotEqual(childPgid, childPid, "foreground child must not be placed in its own pgrp")
            }
        }

        // 2) non-foreground isolates `run` + child into `run`'s new process group
        //    (child_pgid != caller_pgid AND child_pgid != child_pid, i.e. child_pgid == run_pid)
        let anFile = harness.rootDir.appendingPathComponent("bg.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())
        let bgRes = try runProcess(
            executable: callerWrapper,
            arguments: [
                swapTestBin.path,
                "run", "--an-file", anFile.path,
                "--test-dir", harness.rootDir.path,
                "--agy-bin", pgidScript.path,
                "--"
            ]
        )
        XCTAssertEqual(bgRes.exitCode, 0, "stderr: \(bgRes.stderr)")
        let bgLines = bgRes.stdout.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(bgLines.count, 2, "stdout: \(bgRes.stdout)")
        if bgLines.count == 2 {
            let callerCols = bgLines[0].split(separator: " ")
            let childCols = bgLines[1].split(separator: " ")
            if callerCols.count == 3 && childCols.count == 3 {
                let callerPgid = Int32(callerCols[2])
                let childPid = Int32(childCols[1])
                let childPgid = Int32(childCols[2])
                XCTAssertNotEqual(childPgid, callerPgid, "non-foreground child must be isolated from caller pgrp")
                XCTAssertNotEqual(childPgid, childPid, "non-foreground child must share run's pgrp (not its own)")
            }
        }

        // 3) --foreground waits while spawn.lock is exclusively held
        let lockMgr = LockManager(stateStore: harness.makeStore())
        let heldSpawn = try XCTUnwrap(try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(5.0)))
        let releaseDone = XCTestExpectation(description: "spawn.lock released")
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            heldSpawn.release()
            releaseDone.fulfill()
        }

        let waitRes = try runProcess(
            executable: swapTestBin,
            arguments: [
                "run", "--foreground",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", "/usr/bin/true",
                "--"
            ]
        )
        let elapsed = Date().timeIntervalSince(start)
        wait(for: [releaseDone], timeout: 5.0)
        XCTAssertEqual(waitRes.exitCode, 0, "stderr: \(waitRes.stderr)")
        XCTAssertGreaterThanOrEqual(elapsed, 0.45, "run --foreground did not wait for spawn.lock")
    }

    func testCLIForegroundSigintIgnoredAndSigtermSighup4sKill_C38() throws {
        let swapTestBin = try binaryURL(named: "agy-swap-test")
        let harness = try TestHarness(name: "cli-c38")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        // Subcase A: SIGINT ignored by run --foreground, child traps SIGINT and lives; SIGTERM forwarded and stops child
        do {
            let readyFile = harness.rootDir.appendingPathComponent("ready-a")
            let sigFile = harness.rootDir.appendingPathComponent("sig-a")
            let childScript = try makeExecutableScript(
                in: harness.rootDir,
                name: "sig-child-a.py",
                body: """
                #!/usr/bin/env python3
                import os, signal, sys, time
                sig_path = \(String(reflecting: sigFile.path))
                ready_path = \(String(reflecting: readyFile.path))
                def on_int(s, f):
                    with open(sig_path, 'a') as fp: fp.write('INT\\n')
                def on_term(s, f):
                    with open(sig_path, 'a') as fp: fp.write('TERM\\n')
                    sys.exit(0)
                signal.signal(signal.SIGINT, on_int)
                signal.signal(signal.SIGTERM, on_term)
                tmp_ready = ready_path + '.tmp'
                with open(tmp_ready, 'w') as fp: fp.write(f'{os.getpid()} {os.getpgrp()}\\n')
                os.replace(tmp_ready, ready_path)
                time.sleep(60)
                """
            )

            let proc = Process()
            proc.executableURL = swapTestBin
            proc.arguments = [
                "run", "--foreground",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", childScript.path,
                "--"
            ]
            try proc.run()
            defer {
                if proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                    proc.waitUntilExit()
                }
            }

            let readyDeadline = Date().addingTimeInterval(10.0)
            while proc.isRunning && !FileManager.default.fileExists(atPath: readyFile.path) && Date() < readyDeadline {
                Darwin.usleep(20_000)
            }
            guard FileManager.default.fileExists(atPath: readyFile.path) else {
                XCTFail("child did not start (exit=\(proc.isRunning ? -1 : proc.terminationStatus))")
                return
            }
            let parts = try String(contentsOf: readyFile).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
            let childPID = try XCTUnwrap(parts.first.flatMap { Int32($0) })
            let regFile = harness.makeStore().runningDirectoryURL.appendingPathComponent("\(childPID)")
            // Wait until parent has also installed SIG_IGN for SIGINT and registered childPID in running/.
            while proc.isRunning && !FileManager.default.fileExists(atPath: regFile.path) && Date() < readyDeadline {
                Darwin.usleep(10_000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: regFile.path))

            // Send SIGINT directly to `run --foreground`: run must ignore it and NOT kill child
            _ = Darwin.kill(proc.processIdentifier, SIGINT)
            Darwin.usleep(300_000)
            XCTAssertTrue(proc.isRunning, "run --foreground must not exit on SIGINT while child lives")
            XCTAssertEqual(Darwin.kill(childPID, 0), 0, "child must remain alive when run gets SIGINT")

            // Send SIGINT to child directly (simulating terminal Ctrl-C to fg group): child receives SIGINT (not SIG_IGN!)
            _ = Darwin.kill(childPID, SIGINT)
            let sigDeadline = Date().addingTimeInterval(5.0)
            var sigAfterInt = ""
            while Date() < sigDeadline {
                sigAfterInt = (try? String(contentsOf: sigFile)) ?? ""
                if sigAfterInt.contains("INT") { break }
                Darwin.usleep(20_000)
            }
            XCTAssertTrue(sigAfterInt.contains("INT"), "child did not receive SIGINT (was SIG_IGN inherited?)")
            XCTAssertTrue(proc.isRunning)

            // Send SIGTERM to `run --foreground`: forwarded to child, child exits, registration cleaned
            _ = Darwin.kill(proc.processIdentifier, SIGTERM)
            let exitDeadline = Date().addingTimeInterval(10.0)
            while proc.isRunning && Date() < exitDeadline {
                Darwin.usleep(20_000)
            }
            XCTAssertFalse(proc.isRunning, "run --foreground did not exit after SIGTERM")
            proc.waitUntilExit()
            let sigFinal = (try? String(contentsOf: sigFile)) ?? ""
            XCTAssertTrue(sigFinal.contains("TERM"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: regFile.path))
        }

        // Subcase B: SIGHUP forwarded in --foreground
        do {
            let readyFile = harness.rootDir.appendingPathComponent("ready-hup")
            let sigFile = harness.rootDir.appendingPathComponent("sig-hup")
            let childScript = try makeExecutableScript(
                in: harness.rootDir,
                name: "sig-child-hup.py",
                body: """
                #!/usr/bin/env python3
                import os, signal, sys, time
                def on_hup(s, f):
                    with open(\(String(reflecting: sigFile.path)), 'a') as fp: fp.write('HUP\\n')
                    sys.exit(0)
                signal.signal(signal.SIGHUP, on_hup)
                ready_path = \(String(reflecting: readyFile.path))
                tmp_ready = ready_path + '.tmp'
                with open(tmp_ready, 'w') as fp: fp.write(f'{os.getpid()}\\n')
                os.replace(tmp_ready, ready_path)
                time.sleep(60)
                """
            )
            let proc = Process()
            proc.executableURL = swapTestBin
            proc.arguments = [
                "run", "--foreground",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", childScript.path,
                "--"
            ]
            try proc.run()
            defer {
                if proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                    proc.waitUntilExit()
                }
            }
            let readyDeadline = Date().addingTimeInterval(10.0)
            while proc.isRunning && !FileManager.default.fileExists(atPath: readyFile.path) && Date() < readyDeadline {
                Darwin.usleep(20_000)
            }
            guard FileManager.default.fileExists(atPath: readyFile.path) else {
                XCTFail("SIGHUP child did not start")
                return
            }
            let childPID = try XCTUnwrap(Int32(try String(contentsOf: readyFile).trimmingCharacters(in: .whitespacesAndNewlines)))
            let regFile = harness.makeStore().runningDirectoryURL.appendingPathComponent("\(childPID)")
            while proc.isRunning && !FileManager.default.fileExists(atPath: regFile.path) && Date() < readyDeadline {
                Darwin.usleep(10_000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: regFile.path))

            _ = Darwin.kill(proc.processIdentifier, SIGHUP)
            let exitDeadline = Date().addingTimeInterval(10.0)
            while proc.isRunning && Date() < exitDeadline {
                Darwin.usleep(20_000)
            }
            XCTAssertFalse(proc.isRunning)
            proc.waitUntilExit()
            XCTAssertTrue(((try? String(contentsOf: sigFile)) ?? "").contains("HUP"))
        }

        // Subcase C: child ignores SIGTERM in --foreground -> SIGKILL after ~4s
        do {
            let readyFile = harness.rootDir.appendingPathComponent("ready-kill")
            let childScript = try makeExecutableScript(
                in: harness.rootDir,
                name: "sig-ignore-term.py",
                body: """
                #!/usr/bin/env python3
                import os, signal, time
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                ready_path = \(String(reflecting: readyFile.path))
                tmp_ready = ready_path + '.tmp'
                with open(tmp_ready, 'w') as fp: fp.write(f'{os.getpid()}\\n')
                os.replace(tmp_ready, ready_path)
                time.sleep(60)
                """
            )
            let proc = Process()
            proc.executableURL = swapTestBin
            proc.arguments = [
                "run", "--foreground",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", childScript.path,
                "--"
            ]
            try proc.run()
            defer {
                if proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                    proc.waitUntilExit()
                }
            }
            let readyDeadline = Date().addingTimeInterval(10.0)
            while proc.isRunning && !FileManager.default.fileExists(atPath: readyFile.path) && Date() < readyDeadline {
                Darwin.usleep(20_000)
            }
            guard FileManager.default.fileExists(atPath: readyFile.path) else {
                XCTFail("SIGTERM-ignoring child did not start")
                return
            }
            let childPID = try XCTUnwrap(Int32(try String(contentsOf: readyFile).trimmingCharacters(in: .whitespacesAndNewlines)))
            let regFile = harness.makeStore().runningDirectoryURL.appendingPathComponent("\(childPID)")
            while proc.isRunning && !FileManager.default.fileExists(atPath: regFile.path) && Date() < readyDeadline {
                Darwin.usleep(10_000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: regFile.path))

            let sentAt = Date()
            _ = Darwin.kill(proc.processIdentifier, SIGTERM)
            let exitDeadline = Date().addingTimeInterval(10.0)
            while proc.isRunning && Date() < exitDeadline {
                Darwin.usleep(50_000)
            }
            let elapsed = Date().timeIntervalSince(sentAt)
            XCTAssertFalse(proc.isRunning, "run --foreground did not SIGKILL stubborn child")
            proc.waitUntilExit()
            XCTAssertGreaterThanOrEqual(elapsed, 3.8, "SIGKILL fired too early: \(elapsed)s")
            XCTAssertLessThan(elapsed, 8.0, "SIGKILL took too long: \(elapsed)s")
            XCTAssertEqual(proc.terminationStatus, 128 + SIGKILL)
            XCTAssertNotEqual(Darwin.kill(childPID, 0), 0, "child should be dead after SIGKILL")
            XCTAssertFalse(FileManager.default.fileExists(atPath: regFile.path))
        }

        // Subcase D: SIGINT while waiting on spawn.lock in --foreground aborts immediately
        do {
            let lockMgr = LockManager(stateStore: harness.makeStore())
            let heldSpawn = try XCTUnwrap(try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(5.0)))
            defer { heldSpawn.release() }

            let ranMarker = harness.rootDir.appendingPathComponent("should-not-run")
            let childScript = try makeExecutableScript(
                in: harness.rootDir,
                name: "no-run.sh",
                body: "#!/bin/sh\necho bad > \"\(ranMarker.path)\"\n"
            )
            let proc = Process()
            proc.executableURL = swapTestBin
            proc.arguments = [
                "run", "--foreground",
                "--test-dir", harness.rootDir.path,
                "--agy-bin", childScript.path,
                "--"
            ]
            try proc.run()
            defer {
                if proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                    proc.waitUntilExit()
                }
            }
            Darwin.usleep(400_000)
            _ = Darwin.kill(proc.processIdentifier, SIGINT)
            let deadline = Date().addingTimeInterval(10.0)
            while proc.isRunning && Date() < deadline {
                Darwin.usleep(20_000)
            }
            XCTAssertFalse(proc.isRunning, "run --foreground should abort wait on spawn.lock when receiving SIGINT")
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 128 + SIGINT)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ranMarker.path))
        }
    }

    func testCLIConcurrentUseWithRunExpectAccount_C36() throws {
        let swapTestBin = try binaryURL(named: "agy-swap-test")
        let harness = try TestHarness(name: "cli-c36")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-21T00:00:00Z")!
        try setupAliceAndBob(harness, now: now)

        // Start a long-lived registered child so `use bob` deterministically holds lock + spawn.lock EX
        // at Step 4 until we terminate the blocker after launching the concurrent `run` callers.
        let store = harness.makeStore()
        let blocker = Process()
        blocker.executableURL = URL(fileURLWithPath: "/bin/sleep")
        blocker.arguments = ["30"]
        try blocker.run()
        defer {
            if blocker.isRunning {
                _ = Darwin.kill(blocker.processIdentifier, SIGKILL)
            }
            blocker.waitUntilExit()
            try? RunningRegistry(stateStore: store).unregister(pid: blocker.processIdentifier)
        }
        try RunningRegistry(stateStore: store).register(pid: blocker.processIdentifier, at: Date())

        let useProc = Process()
        useProc.executableURL = swapTestBin
        useProc.arguments = ["use", "bob", "--test-dir", harness.rootDir.path, "--wait", "10s"]
        try useProc.run()
        defer {
            if useProc.isRunning {
                _ = Darwin.kill(useProc.processIdentifier, SIGKILL)
                useProc.waitUntilExit()
            }
        }

        // Deterministically wait until `use bob` BOTH wrote `switching` AND holds `spawn.lock` EX.
        let lockMgr = LockManager(stateStore: store)
        let switchWait = Date().addingTimeInterval(10.0)
        var spawnLockHeldByUse = false
        while useProc.isRunning && Date() < switchWait {
            if store.switchingExists() {
                do {
                    let probe = try lockMgr.acquireSpawnShared(timeout: 0, signalCheck: { nil })
                    probe.release()
                } catch AgySwapError.lockTimeout {
                    spawnLockHeldByUse = true
                    break
                }
            }
            Darwin.usleep(10_000)
        }
        XCTAssertTrue(spawnLockHeldByUse, "use bob did not acquire spawn.lock EX in time")

        let anOk = harness.rootDir.appendingPathComponent("ok.an")
        let anFail = harness.rootDir.appendingPathComponent("fail.an")
        FileManager.default.createFile(atPath: anOk.path, contents: Data())
        FileManager.default.createFile(atPath: anFail.path, contents: Data())

        let runMatch = Process()
        runMatch.executableURL = swapTestBin
        runMatch.arguments = [
            "run", "--an-file", anOk.path,
            "--expect-account", "bob",
            "--test-dir", harness.rootDir.path,
            "--agy-bin", "/usr/bin/true",
            "--"
        ]
        try runMatch.run()

        let runMismatch = Process()
        runMismatch.executableURL = swapTestBin
        runMismatch.arguments = [
            "run", "--an-file", anFail.path,
            "--expect-account", "alice",
            "--test-dir", harness.rootDir.path,
            "--agy-bin", "/usr/bin/true",
            "--"
        ]
        let mismatchErr = Pipe()
        runMismatch.standardError = mismatchErr
        try runMismatch.run()

        // Let concurrent `run` callers enter `spawn.lock` wait, then release blocker so `use bob` completes.
        Darwin.usleep(150_000)
        if blocker.isRunning {
            _ = Darwin.kill(blocker.processIdentifier, SIGKILL)
        }
        blocker.waitUntilExit()
        try? RunningRegistry(stateStore: store).unregister(pid: blocker.processIdentifier)
        useProc.waitUntilExit()
        runMatch.waitUntilExit()
        runMismatch.waitUntilExit()

        XCTAssertEqual(useProc.terminationStatus, 0)
        XCTAssertEqual(runMatch.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: anOk, encoding: .utf8), "bob 4\n")
        XCTAssertEqual(runMismatch.terminationStatus, 12)
        let errText = String(data: mismatchErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(errText.contains("現用帳號是 bob，不是 alice"), "stderr: \(errText)")
    }

    func testCLIProductionAndTestBuildFlagGuards_C18_C28() throws {
        let prodBin = try binaryURL(named: "agy-swap")
        let testBin = try binaryURL(named: "agy-swap-test")
        let harness = try TestHarness(name: "cli-guards")
        defer { harness.cleanup() }

        // Production binary rejects --test-dir, --agy-bin, --lock-wait with exit 2 (never touches keychain)
        XCTAssertEqual(try runProcess(executable: prodBin, arguments: ["status", "--test-dir", harness.rootDir.path]).exitCode, 2)
        XCTAssertEqual(try runProcess(executable: prodBin, arguments: ["run", "--foreground", "--agy-bin", "/usr/bin/true", "--"]).exitCode, 2)
        XCTAssertEqual(try runProcess(executable: prodBin, arguments: ["status", "--lock-wait", "1s"]).exitCode, 2)

        // Test binary requires --test-dir on all subcommands and --agy-bin on run
        XCTAssertEqual(try runProcess(executable: testBin, arguments: ["status"]).exitCode, 2)
        XCTAssertEqual(try runProcess(executable: testBin, arguments: ["run", "--foreground", "--test-dir", harness.rootDir.path, "--"]).exitCode, 2)
    }
}
