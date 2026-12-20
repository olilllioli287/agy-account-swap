import Darwin
import Foundation
import XCTest
@testable import AgySwapCore
@testable import AgySwapTestSupport

final class RunAndRegistryTests: XCTestCase {
    func testRegisterAndUnregisterDoNotBlockOnStateLock() throws {
        let harness = try TestHarness(name: "reg-nolock")
        defer { harness.cleanup() }

        let store = harness.makeStore()
        let lockMgr = LockManager(stateStore: store)
        let heldLock = try lockMgr.acquireStateLock(timeout: 2.0)
        defer { heldLock.release() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        // Both register and unregister succeed immediately while <state>/lock is held
        XCTAssertEqual(harness.runCLI(["register", "12345"], now: now).exitCode, 0)
        let regFile = store.runningDirectoryURL.appendingPathComponent("12345")
        XCTAssertTrue(FileManager.default.fileExists(atPath: regFile.path))

        XCTAssertEqual(harness.runCLI(["unregister", "12345"], now: now).exitCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: regFile.path))

        // Unregistering non-existent PID still succeeds (exit 0)
        XCTAssertEqual(harness.runCLI(["unregister", "999999"], now: now).exitCode, 0)
    }

    func testPIDReuseAndDeadPIDCleanup() throws {
        let harness = try TestHarness(name: "pid-reuse")
        defer { harness.cleanup() }

        let tReg = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        let store = harness.makeStore()
        let registry = RunningRegistry(stateStore: store)

        // 77777 is reused later at 12:05:00
        try registry.register(pid: 77777, at: tReg)
        // 88888 started before registration at 11:55:00 -> still alive
        try registry.register(pid: 88888, at: tReg)
        // 999999 does not exist anywhere -> dead
        try registry.register(pid: 999999, at: tReg)

        try harness.writeProcs([
            [
                "pid": 77777,
                "path": "/bin/sleep",
                "start_time": "2026-11-19T12:05:00Z"
            ],
            [
                "pid": 88888,
                "path": "/tmp/fake-agy",
                "start_time": "2026-11-19T11:55:00Z"
            ]
        ])

        let inspector = FileProcessInspector(testDirectory: harness.rootDir)
        let live = registry.pruneAndListActivePIDs(inspector: inspector)
        XCTAssertEqual(live, [88888])

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.runningDirectoryURL.appendingPathComponent("77777").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.runningDirectoryURL.appendingPathComponent("88888").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.runningDirectoryURL.appendingPathComponent("999999").path))
    }

    func testRunWritesAnFilePassesExitCodeAndCleansRunning() throws {
        let harness = try TestHarness(name: "run-exec")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)

        let anFile = harness.rootDir.appendingPathComponent("caller.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        let res = harness.runCLI([
            "run",
            "--an-file", anFile.path,
            "--agy-bin", "/bin/sh",
            "--", "-c", "exit 42"
        ], now: now)
        XCTAssertEqual(res.exitCode, 42)

        let anText = try String(contentsOf: anFile, encoding: .utf8)
        XCTAssertEqual(anText, "alice 1\n")

        let runningEntries = (try? FileManager.default.contentsOfDirectory(atPath: harness.makeStore().runningDirectoryURL.path)) ?? []
        XCTAssertTrue(runningEntries.isEmpty)
    }

    func testRunSignalKilledChildReturns128PlusSignal() throws {
        let harness = try TestHarness(name: "run-sig")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        let anFile = harness.rootDir.appendingPathComponent("caller.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        let res = harness.runCLI([
            "run",
            "--an-file", anFile.path,
            "--agy-bin", "/bin/sh",
            "--", "-c", "kill -TERM $$"
        ], now: now)
        XCTAssertEqual(res.exitCode, 128 + SIGTERM)
        XCTAssertEqual(try String(contentsOf: anFile, encoding: .utf8), "unknown 0\n")
    }

    func testTestClockLoaderParsingAndValidation() throws {
        let clock = try TestClockLoader.load(environment: ["AGY_SWAP_TEST_NOW": "2026-11-19T12:34:56Z"])
        XCTAssertEqual(ISODateCoding.format(clock.now()), "2026-11-19T12:34:56Z")

        XCTAssertThrowsError(try TestClockLoader.load(environment: ["AGY_SWAP_TEST_NOW": "invalid-time"]))
    }

    func testRunRespectsLockWaitOnSpawnLockTimeout() throws {
        let harness = try TestHarness(name: "run-lock-wait")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        let store = harness.makeStore()
        let lockMgr = LockManager(stateStore: store)
        let spawnExclusive = try XCTUnwrap(try lockMgr.acquireSpawnExclusive(until: Date().addingTimeInterval(5.0)))
        defer { spawnExclusive.release() }

        let anFile = harness.rootDir.appendingPathComponent("caller.an")
        FileManager.default.createFile(atPath: anFile.path, contents: Data())

        let res = harness.runCLI([
            "run",
            "--an-file", anFile.path,
            "--agy-bin", "/usr/bin/true",
            "--lock-wait", "150ms",
            "--"
        ], now: now)
        XCTAssertEqual(res.exitCode, AgySwapExitCode.lockTimeout)
    }

    func testRunningRegistryCleansExitedRealChildViaKillZero() throws {
        let harness = try TestHarness(name: "sigkill-orphan")
        defer { harness.cleanup() }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try proc.run()
        let deadChildPID = proc.processIdentifier
        proc.waitUntilExit()

        let store = harness.makeStore()
        let registry = RunningRegistry(stateStore: store)
        try registry.register(pid: deadChildPID, at: Date())
        let regFile = store.runningDirectoryURL.appendingPathComponent("\(deadChildPID)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: regFile.path))

        let inspector = FileProcessInspector(testDirectory: harness.rootDir)
        let active = registry.pruneAndListActivePIDs(inspector: inspector)
        XCTAssertFalse(active.contains(deadChildPID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: regFile.path))
    }
}
