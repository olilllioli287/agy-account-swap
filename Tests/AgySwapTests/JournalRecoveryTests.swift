import Foundation
import XCTest
@testable import AgySwapCore

final class JournalRecoveryTests: XCTestCase {
    private func setupAliceAndCarol(_ harness: TestHarness, now: Date) throws {
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: now).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["use", "alice"], now: now).exitCode, 0)
        // active = alice, gen = 3
    }

    func testJournalRecoveryWhenLiveMatchesTo() throws {
        let harness = try TestHarness(name: "journal-to")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupAliceAndCarol(harness, now: now)

        let store = harness.makeStore()
        try store.saveJournal(JournalEntry(
            from: "alice",
            to: "carol",
            gen: 3,
            pool: "gemini",
            command: "switch-for",
            startedAt: ISODateCoding.format(now)
        ))
        // Simulate crash after updating live slot to carol, before step 8 updated state.json
        try harness.writeLiveCredential(token: "tok-carol")

        // Next lock-acquiring command recovers first
        XCTAssertEqual(harness.runCLI(["mark", "claude-gpt", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        let state = try store.loadState()
        XCTAssertEqual(state.active, "carol")
        XCTAssertEqual(state.gen, 4)
        XCTAssertFalse(state.mismatch)
        XCTAssertNil(try store.loadJournal())
        XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\trecovered") }))
    }

    func testJournalRecoveryWhenLiveMatchesFrom() throws {
        let harness = try TestHarness(name: "journal-from")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupAliceAndCarol(harness, now: now)

        let store = harness.makeStore()
        try store.saveJournal(JournalEntry(
            from: "alice",
            to: "carol",
            gen: 3,
            pool: "gemini",
            command: "switch-for",
            startedAt: ISODateCoding.format(now)
        ))
        // Live slot still equals alice

        XCTAssertEqual(harness.runCLI(["mark", "claude-gpt", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        let state = try store.loadState()
        XCTAssertEqual(state.active, "alice")
        XCTAssertEqual(state.gen, 3)
        XCTAssertFalse(state.mismatch)
        XCTAssertNil(try store.loadJournal())
        XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\trecovered") }))
    }

    func testJournalRecoveryMismatchBlocksSwitchUntilSave() throws {
        let harness = try TestHarness(name: "journal-mismatch")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupAliceAndCarol(harness, now: now)

        let store = harness.makeStore()
        try store.saveJournal(JournalEntry(
            from: "alice",
            to: "carol",
            gen: 3,
            pool: "gemini",
            command: "switch-for",
            startedAt: ISODateCoding.format(now)
        ))
        // Live matches neither alice nor carol
        try harness.writeLiveCredential(token: "tok-corrupted")

        // Trigger lock recovery
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        let state = try store.loadState()
        XCTAssertTrue(state.mismatch)
        XCTAssertNil(try store.loadJournal())

        // need reports mismatch 3; switch-for always returns 6 even if from-gen differs
        let needRes = harness.runCLI(["need", "gemini"], now: now)
        XCTAssertEqual(needRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "mismatch 3")

        let swRes = harness.runCLI(["switch-for", "gemini", "--from-gen", "99"], now: now)
        XCTAssertEqual(swRes.exitCode, AgySwapExitCode.identityMismatch)

        // Even if live was manually restored to tok-alice without `save`, switch-for remains blocked until user runs `save`
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now).exitCode, AgySwapExitCode.identityMismatch)

        // User runs `save alice` -> clears mismatch -> switching works again
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        XCTAssertFalse(try store.loadState().mismatch)
        XCTAssertEqual(harness.runCLI(["switch-for", "gemini", "--from-gen", "4"], now: now).exitCode, 0)
        XCTAssertEqual(try store.loadState().active, "carol")
    }

    func testStep7RollbackFailureKeepsJournalForNextRecovery() throws {
        let harness = try TestHarness(name: "journal-rollback-fail")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupAliceAndCarol(harness, now: now)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)

        try harness.writeInject(InjectConfig(liveWriteFail: true, liveRollbackFail: true))
        let res = harness.runCLI(["switch-for", "gemini", "--from-gen", "3"], now: now)
        XCTAssertEqual(res.exitCode, AgySwapExitCode.liveWriteFailed)

        let store = harness.makeStore()
        // Journal MUST be preserved when rollback fails
        XCTAssertNotNil(try store.loadJournal())

        // Next lock acquisition reconciles journal cleanly (live is still alice)
        harness.clearInject()
        XCTAssertEqual(harness.runCLI(["mark", "claude-gpt", "--account", "alice", "--gen", "3"], now: now).exitCode, 0)
        XCTAssertNil(try store.loadJournal())
        XCTAssertEqual(try store.loadState().active, "alice")
    }

    func testStaleSwitchingCleanedUpByStatusWhileActiveLockReportsSwitchingTrue() throws {
        let harness = try TestHarness(name: "stale-switching")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try setupAliceAndCarol(harness, now: now)
        let store = harness.makeStore()

        // Case 1: lock is held -> status --json reports switching = true and does not delete marker
        let lockMgr = LockManager(stateStore: store)
        let lock = try lockMgr.acquireStateLock(timeout: 2.0)
        try store.saveSwitching(SwitchingMarker(target: "carol", startedAt: ISODateCoding.format(now), pid: getpid()))

        let activeStatus = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(activeStatus.exitCode, 0)
        let activeObj = try JSONSerialization.jsonObject(with: Data(activeStatus.stdout.utf8)) as? [String: Any]
        XCTAssertEqual(activeObj?["switching"] as? Bool, true)
        XCTAssertTrue(store.switchingExists())

        // Case 2: lock released (simulating crashed holder SIGKILL) -> status cleans up marker & logs stale-cleared
        lock.release()
        let staleStatus = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(staleStatus.exitCode, 0)
        let staleObj = try JSONSerialization.jsonObject(with: Data(staleStatus.stdout.utf8)) as? [String: Any]
        XCTAssertEqual(staleObj?["switching"] as? Bool, false)
        XCTAssertFalse(store.switchingExists())
        XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.hasSuffix("\t0\tstale-cleared") }))
    }
}
