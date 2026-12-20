import Foundation
import XCTest
@testable import AgySwapCore

final class MarkAndStatusTests: XCTestCase {
    func testMarkDefaultOneHourAndKeepLaterUntil() throws {
        let harness = try TestHarness(name: "mark-max")
        defer { harness.cleanup() }

        let t0 = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: t0).exitCode, 0)

        // First mark with explicit far-future until = 16:00
        XCTAssertEqual(
            harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "1", "--until", "2026-11-19T16:00:00Z"], now: t0).exitCode,
            0
        )

        // Second mark without --until (defaults to 13:00) must NOT overwrite 16:00 (C24)
        XCTAssertEqual(
            harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "1"], now: t0).exitCode,
            0
        )
        let stateAfterSecond = try harness.makeStore().loadState()
        XCTAssertEqual(stateAfterSecond.exhausted["alice"]?["gemini"], "2026-11-19T16:00:00Z")

        // Third mark without --until at 15:30 (1h later = 16:30) updates to 16:30
        let tLater = ISODateCoding.parse("2026-11-19T15:30:00Z")!
        XCTAssertEqual(
            harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "1"], now: tLater).exitCode,
            0
        )
        let stateAfterThird = try harness.makeStore().loadState()
        XCTAssertEqual(stateAfterThird.exhausted["alice"]?["gemini"], "2026-11-19T16:30:00Z")

        let markLogLines = harness.readSwapLogLines().filter { $0.contains("\tmark\t") && $0.hasSuffix("\t0\tmarked\tgen=1") }
        XCTAssertEqual(markLogLines.count, 3)
    }

    func testMarkInvalidAndReSaveClearsInvalidFlag() throws {
        let harness = try TestHarness(name: "mark-invalid")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: now).exitCode, 0)

        XCTAssertEqual(harness.runCLI(["mark-invalid", "--account", "alice", "--gen", "2"], now: now).exitCode, 0)
        XCTAssertTrue(try harness.makeStore().loadState().invalidAccounts.contains("alice"))
        XCTAssertTrue(harness.readSwapLogLines().contains(where: { $0.contains("\tmark-invalid\t") && $0.hasSuffix("\t0\tmarked-invalid\tgen=2") }))

        // Re-save alice clears invalid flag and leaves carol backup & live slot byte-for-byte unchanged
        let carolBefore = harness.readBackupSlot(account: "carol")
        let liveBefore = harness.makeCredentialData(token: "tok-alice-refreshed", email: "refreshed@example.com")
        try harness.writeLiveSlot(liveBefore)
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        XCTAssertFalse(try harness.makeStore().loadState().invalidAccounts.contains("alice"))
        XCTAssertEqual(harness.readBackupSlot(account: "carol"), carolBefore)
        XCTAssertEqual(harness.readLiveSlot(), liveBefore)
        XCTAssertEqual(harness.readBackupSlot(account: "alice"), liveBefore)
    }

    func testStatusJSONFieldsNullsSortingAndNoSecretLeak() throws {
        let harness = try TestHarness(name: "status-json")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!

        // Empty state has explicit JSON nulls
        let emptyStatus = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(emptyStatus.exitCode, 0)
        let emptyObj = try JSONSerialization.jsonObject(with: Data(emptyStatus.stdout.utf8)) as? [String: Any]
        XCTAssertTrue(emptyObj?["active"] is NSNull)
        XCTAssertTrue(emptyObj?["live_matches"] is NSNull)
        XCTAssertTrue(emptyObj?["last_switch"] is NSNull)
        XCTAssertEqual(emptyObj?["gen"] as? Int, 0)
        XCTAssertEqual(emptyObj?["switching"] as? Bool, false)
        XCTAssertEqual((emptyObj?["accounts"] as? [[String: Any]])?.count, 0)

        // Save two accounts with distinctive secret tokens
        let secret1 = "SECRET-TOKEN-ALICE-XYZ123"
        let secret2 = "SECRET-TOKEN-CAROL-ABC789"
        try harness.writeLiveCredential(token: secret2)
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: now).exitCode, 0)
        try harness.writeLiveCredential(token: secret1)
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "carol", "--gen", "2", "--until", "2026-11-19T14:00:00Z"], now: now).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["use", "carol"], now: now).exitCode, 0)

        let fullJSON = harness.runCLI(["status", "--json"], now: now)
        XCTAssertEqual(fullJSON.exitCode, 0)
        let fullObj = try JSONSerialization.jsonObject(with: Data(fullJSON.stdout.utf8)) as? [String: Any]
        XCTAssertEqual(fullObj?["active"] as? String, "carol")
        XCTAssertEqual(fullObj?["live_matches"] as? String, "carol")
        XCTAssertEqual(fullObj?["gen"] as? Int, 3)
        XCTAssertEqual(fullObj?["last_switch"] as? String, "2026-11-19T12:00:00Z")

        let accounts = fullObj?["accounts"] as? [[String: Any]]
        XCTAssertEqual(accounts?.map { $0["name"] as? String }, ["alice", "carol"])

        let humanStatus = harness.runCLI(["status"], now: now)
        XCTAssertEqual(humanStatus.exitCode, 0)
        XCTAssertTrue(humanStatus.stdout.contains("2026-11-19T14:00:00Z"))

        // C19: verify secret tokens never appear in outputs, swap.log, or state.json
        let stateText = (try? String(contentsOf: harness.makeStore().stateFileURL)) ?? ""
        let logText = harness.readSwapLogLines().joined(separator: "\n")
        for haystack in [fullJSON.stdout, fullJSON.stderr, humanStatus.stdout, humanStatus.stderr, stateText, logText] {
            XCTAssertFalse(haystack.contains(secret1))
            XCTAssertFalse(haystack.contains(secret2))
            XCTAssertFalse(haystack.contains("access-"))
        }

        // Verify swap.log switched count (only `use carol` should be `switched`)
        let switchedLines = harness.readSwapLogLines().filter { $0.hasSuffix("\tswitched") }
        XCTAssertEqual(switchedLines.count, 1)
    }
}
