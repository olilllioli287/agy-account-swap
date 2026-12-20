import Foundation
import XCTest
@testable import AgySwapCore

final class ParsingAndNeedTests: XCTestCase {
    func testAccountNameValidation() {
        XCTAssertTrue(AccountName.isValid("alice"))
        XCTAssertTrue(AccountName.isValid("carol"))
        XCTAssertTrue(AccountName.isValid("a_B-9"))
        XCTAssertTrue(AccountName.isValid(String(repeating: "a", count: 32)))

        XCTAssertFalse(AccountName.isValid(""))
        XCTAssertFalse(AccountName.isValid(String(repeating: "a", count: 33)))
        XCTAssertFalse(AccountName.isValid("a/b"))
        XCTAssertFalse(AccountName.isValid("a.b"))
        XCTAssertFalse(AccountName.isValid("a b"))
        XCTAssertFalse(AccountName.isValid("帳號"))
    }

    func testDurationParser() {
        XCTAssertEqual(DurationParser.parse("500ms"), 0.5)
        XCTAssertEqual(DurationParser.parse("5s"), 5.0)
        XCTAssertEqual(DurationParser.parse("15m"), 900.0)
        XCTAssertEqual(DurationParser.parse("1h"), 3600.0)

        XCTAssertNil(DurationParser.parse(""))
        XCTAssertNil(DurationParser.parse("0s"))
        XCTAssertNil(DurationParser.parse("-5s"))
        XCTAssertNil(DurationParser.parse("15"))
        XCTAssertNil(DurationParser.parse("abc"))
    }

    func testISODateParsing() {
        XCTAssertNotNil(ISODateCoding.parse("2026-11-19T12:00:00Z"))
        XCTAssertNotNil(ISODateCoding.parse("2026-11-19T12:00:00.123456Z"))
        XCTAssertNotNil(ISODateCoding.parse("2026-11-19T20:00:00+08:00"))
        XCTAssertNil(ISODateCoding.parse("not-a-date"))
    }

    func testExtractRefreshTokenFromGoKeyringBase64NestedToken() {
        let json = #"{"token":{"access_token":"fake-access-b64","refresh_token":"fake-rt-base64","token_type":"Bearer"},"email":"fake@example.com"}"#
        let encoded = "go-keyring-base64:" + Data(json.utf8).base64EncodedString()
        XCTAssertEqual(CredentialParser.extractRefreshToken(from: Data(encoded.utf8)), "fake-rt-base64")
    }

    func testExtractRefreshTokenFromGoKeyringEncodedNestedToken() {
        let json = #"{"token":{"access_token":"fake-access-hex","refresh_token":"fake-rt-hex"}}"#
        let lowerHex = "go-keyring-encoded:" + hexEncode(Data(json.utf8), uppercase: false)
        let upperHex = "go-keyring-encoded:" + hexEncode(Data(json.utf8), uppercase: true)
        XCTAssertEqual(CredentialParser.extractRefreshToken(from: Data(lowerHex.utf8)), "fake-rt-hex")
        XCTAssertEqual(CredentialParser.extractRefreshToken(from: Data(upperHex.utf8)), "fake-rt-hex")
    }

    func testExtractRefreshTokenFromDirectNestedJSONAndPrecedence() {
        let nestedOnly = #"{"token":{"refresh_token":"fake-rt-nested"}}"#
        XCTAssertEqual(CredentialParser.extractRefreshToken(from: Data(nestedOnly.utf8)), "fake-rt-nested")

        let bothPresent = #"{"token":{"refresh_token":"fake-rt-inner"},"refresh_token":"fake-rt-outer"}"#
        XCTAssertEqual(CredentialParser.extractRefreshToken(from: Data(bothPresent.utf8)), "fake-rt-inner")
    }

    func testExtractRefreshTokenFromLegacyTopLevelFormat() {
        let legacy = #"{"refresh_token":"fake-rt-legacy"}"#
        XCTAssertEqual(CredentialParser.extractRefreshToken(from: Data(legacy.utf8)), "fake-rt-legacy")
    }

    func testExtractRefreshTokenReturnsNilOnInvalidPayloads() {
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data("go-keyring-base64:not-valid-base64!!!".utf8)))
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data("go-keyring-base64:".utf8)))
        let nonJSONBase64 = "go-keyring-base64:" + Data("not-json".utf8).base64EncodedString()
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data(nonJSONBase64.utf8)))

        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data("go-keyring-encoded:7b2".utf8)))
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data("go-keyring-encoded:zzzz".utf8)))
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data("go-keyring-encoded:+a".utf8)))
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data("go-keyring-encoded:".utf8)))
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data([0xFF, 0xFE, 0xFD])))
    }

    func testExtractRefreshTokenReturnsNilWhenMissingOrEmpty() {
        let missingInTokenObject = #"{"token":{"access_token":"fake-access-only","token_type":"Bearer"}}"#
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data(missingInTokenObject.utf8)))

        let emptyInTokenObject = #"{"token":{"refresh_token":""}}"#
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data(emptyInTokenObject.utf8)))

        let emptyTopLevel = #"{"refresh_token":""}"#
        XCTAssertNil(CredentialParser.extractRefreshToken(from: Data(emptyTopLevel.utf8)))
    }

    private func hexEncode(_ data: Data, uppercase: Bool) -> String {
        data.map { (byte: UInt8) -> String in
            let hex = String(byte, radix: 16, uppercase: uppercase)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    func testNeedZeroAndOneAccount() throws {
        let harness = try TestHarness(name: "need-0-1")
        defer { harness.cleanup() }

        let now = ISODateCoding.parse("2026-11-19T12:00:00Z")!

        // 0 accounts -> unknown 0
        let r0 = harness.runCLI(["need", "gemini"], now: now)
        XCTAssertEqual(r0.exitCode, 0)
        XCTAssertEqual(r0.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "unknown 0")

        // 1 account saved -> unknown 1
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: now).exitCode, 0)

        let r1 = harness.runCLI(["need", "gemini"], now: now)
        XCTAssertEqual(r1.exitCode, 0)
        XCTAssertEqual(r1.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "unknown 1")
    }

    func testNeedTwoAccountsSelectionAndSorting() throws {
        let harness = try TestHarness(name: "need-selection")
        defer { harness.cleanup() }

        let t0 = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: t0).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-zeta")
        XCTAssertEqual(harness.runCLI(["save", "zeta"], now: t0).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-alpha")
        XCTAssertEqual(harness.runCLI(["save", "alpha"], now: t0).exitCode, 0)

        // Active is alpha, usable -> ok alpha 3
        let okRes = harness.runCLI(["need", "gemini"], now: t0)
        XCTAssertEqual(okRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "ok alpha 3")

        // Exhaust alpha until 13:00 -> should pick sorted first among others ("alice" before "zeta")
        XCTAssertEqual(
            harness.runCLI(["mark", "gemini", "--account", "alpha", "--gen", "3", "--until", "2026-11-19T13:00:00Z"], now: t0).exitCode,
            0
        )
        let swRes = harness.runCLI(["need", "gemini"], now: t0)
        XCTAssertEqual(swRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "switch alice 3")

        // Claude-gpt pool is unaffected
        let otherPool = harness.runCLI(["need", "claude-gpt"], now: t0)
        XCTAssertEqual(otherPool.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "ok alpha 3")

        // After 13:00 -> alpha exhaustion expired -> ok alpha 3
        let tAfter = ISODateCoding.parse("2026-11-19T13:00:01Z")!
        let expiredRes = harness.runCLI(["need", "gemini"], now: tAfter)
        XCTAssertEqual(expiredRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "ok alpha 3")
    }

    func testNeedNoneEarliestAndInvalidBoundaries() throws {
        let harness = try TestHarness(name: "need-none")
        defer { harness.cleanup() }

        let t0 = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: t0).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: t0).exitCode, 0)

        // Both exhausted -> earliest until
        XCTAssertEqual(
            harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "2", "--until", "2026-11-19T15:00:00Z"], now: t0).exitCode,
            0
        )
        XCTAssertEqual(
            harness.runCLI(["mark", "gemini", "--account", "carol", "--gen", "2", "--until", "2026-11-19T14:00:00Z"], now: t0).exitCode,
            0
        )
        let bothExhausted = harness.runCLI(["need", "gemini"], now: t0)
        XCTAssertEqual(bothExhausted.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "none 2026-11-19T14:00:00Z")

        // Mark carol invalid -> only alice has valid future recovery at 15:00
        XCTAssertEqual(
            harness.runCLI(["mark-invalid", "--account", "carol", "--gen", "2"], now: t0).exitCode,
            0
        )
        let oneInvalidOneExhausted = harness.runCLI(["need", "gemini"], now: t0)
        XCTAssertEqual(oneInvalidOneExhausted.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "none 2026-11-19T15:00:00Z")

        // Mark alice invalid too -> all invalid -> none invalid
        XCTAssertEqual(
            harness.runCLI(["mark-invalid", "--account", "alice", "--gen", "2"], now: t0).exitCode,
            0
        )
        let allInvalid = harness.runCLI(["need", "gemini"], now: t0)
        XCTAssertEqual(allInvalid.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "none invalid")
    }

    func testNeedMismatchWhenLiveDoesNotMatchAnyBackup() throws {
        let harness = try TestHarness(name: "need-mismatch")
        defer { harness.cleanup() }

        let t0 = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        try harness.writeLiveCredential(token: "tok-alice")
        XCTAssertEqual(harness.runCLI(["save", "alice"], now: t0).exitCode, 0)
        try harness.writeLiveCredential(token: "tok-carol")
        XCTAssertEqual(harness.runCLI(["save", "carol"], now: t0).exitCode, 0)

        try harness.writeLiveCredential(token: "tok-unknown-third")
        let res = harness.runCLI(["need", "gemini"], now: t0)
        XCTAssertEqual(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "mismatch 2")
    }

    func testNeedHonorsPriorityFileOrder() throws {
        let harness = try TestHarness(name: "need-priority")
        defer { harness.cleanup() }
        let t0 = ISODateCoding.parse("2026-11-19T12:00:00Z")!
        for name in ["zeta", "alice", "alpha"] {
            try harness.writeLiveCredential(token: "tok-\(name)")
            XCTAssertEqual(harness.runCLI(["save", name], now: t0).exitCode, 0)
        }
        // Active is alpha; exhaust it. Without priority -> alphabetical first other ("alice").
        XCTAssertEqual(harness.runCLI(["mark", "gemini", "--account", "alpha", "--gen", "3", "--until", "2026-11-19T13:00:00Z"], now: t0).exitCode, 0)
        XCTAssertEqual(harness.runCLI(["need", "gemini"], now: t0).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "switch alice 3")
        // With priority.txt listing zeta first -> zeta.
        try "# comment\nzeta\nunknown\n".write(to: harness.stateDir.appendingPathComponent("priority.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(harness.runCLI(["need", "gemini"], now: t0).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "switch zeta 3")
    }
}
