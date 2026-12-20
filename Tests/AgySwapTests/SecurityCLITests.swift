import Darwin
import Foundation
import XCTest
@testable import AgySwapCore

final class SecurityCLITests: XCTestCase {
    private func fakeSecurityURL() throws -> URL {
        // This file lives at <repo>/Tests/AgySwapTests/SecurityCLITests.swift;
        // the fake `security` test double lives at <repo>/Tests/fixtures/fake-security
        let thisFile = URL(fileURLWithPath: #filePath)
        let testsDir = thisFile
            .deletingLastPathComponent() // AgySwapTests
            .deletingLastPathComponent() // Tests
        let script = testsDir.appendingPathComponent("fixtures/fake-security")
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: script.path),
            "fake-security script must exist and be executable at \(script.path)"
        )
        return script
    }

    private func makeSecurityDir(_ harness: TestHarness) throws -> URL {
        let dir = harness.rootDir.appendingPathComponent("fake-security-state", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        return dir
    }

    private func makeBase64Credential(token: String, email: String = "user@example.com") -> Data {
        let obj: [String: Any] = [
            "token": ["refresh_token": token, "access_token": "acc-\(token)"],
            "email": email
        ]
        let jsonData = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        let encoded = "go-keyring-base64:" + jsonData.base64EncodedString()
        return Data(encoded.utf8)
    }

    private func readCallsLog(_ secDir: URL) throws -> [[String: Any]] {
        let url = secDir.appendingPathComponent("calls.log")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(whereSeparator: \.isNewline).map { line in
            let data = Data(line.utf8)
            let obj = try JSONSerialization.jsonObject(with: data, options: [])
            return obj as? [String: Any] ?? [:]
        }
    }

    private func readArgvLog(_ secDir: URL) -> String {
        let url = secDir.appendingPathComponent("argv.log")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    private func makeExecutableScript(in dir: URL, name: String, content: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func waitForProcessDead(pid: Int32, timeout: TimeInterval = 2.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Darwin.kill(pid, 0) == -1 && errno == ESRCH {
                return true
            }
            Darwin.usleep(20_000)
        }
        return Darwin.kill(pid, 0) == -1 && errno == ESRCH
    }

    // MARK: - 1. Read cases

    func testReadExistsNotFoundNon44ErrorHexMultilineAndControlChars() throws {
        let harness = try TestHarness(name: "sec-read")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()

        let cli = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )

        // Not found (exit 44) -> nil
        let missing = try cli.readGenericPassword(service: "gemini", account: "antigravity")
        XCTAssertNil(missing)

        // Exists -> exact byte-for-byte value
        let expected = Data("go-keyring-base64:ZmFrZS10ZXN0LXZhbHVl".utf8)
        try cli.writeGenericPassword(service: "gemini", account: "antigravity", value: expected)
        let found = try cli.readGenericPassword(service: "gemini", account: "antigravity")
        XCTAssertEqual(found, expected)

        // Other non-zero exit code (36) -> keychainFailure with status 36
        let cliFailRead = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "fail-read:36"]
        )
        XCTAssertThrowsError(try cliFailRead.readGenericPassword(service: "gemini", account: "antigravity")) { error in
            guard case AgySwapError.keychainFailure(let status, let service, let account, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(status, 36)
            XCTAssertEqual(service, "gemini")
            XCTAssertEqual(account, "antigravity")
            XCTAssertTrue(detail.contains("User interaction is not allowed"))
        }

        // Hex output -> rejected
        let cliHex = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "hex"]
        )
        XCTAssertThrowsError(try cliHex.readGenericPassword(service: "gemini", account: "antigravity")) { error in
            guard case AgySwapError.keychainFailure(let status, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(status, SecurityCLI.invalidReadOutputStatus)
            XCTAssertTrue(detail.contains("十六進位"))
        }

        // Multiline output -> rejected
        let cliMulti = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "multiline"]
        )
        XCTAssertThrowsError(try cliMulti.readGenericPassword(service: "gemini", account: "antigravity")) { error in
            guard case AgySwapError.keychainFailure(let status, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(status, SecurityCLI.invalidReadOutputStatus)
            XCTAssertTrue(detail.contains("控制字元") || detail.contains("多行"))
        }

        // Non-UTF-8 raw bytes from security -> rejected
        let badUtf8Script = try makeExecutableScript(
            in: harness.rootDir,
            name: "bad-utf8-sec",
            content: "#!/usr/bin/env python3\nimport sys\nsys.stdout.buffer.write(b'\\xff\\xfe\\x80\\n')\n"
        )
        let cliBadUtf8 = SecurityCLI(executablePath: badUtf8Script.path, timeout: 10.0)
        XCTAssertThrowsError(try cliBadUtf8.readGenericPassword(service: "gemini", account: "antigravity")) { error in
            guard case AgySwapError.keychainFailure(let status, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(status, SecurityCLI.invalidReadOutputStatus)
            XCTAssertTrue(detail.contains("UTF-8"))
        }
    }

    // MARK: - 2 & 3. Write roundtrip, -U update, created-new-item notice, special chars, value never in argv

    func testWriteRoundtripCreateNoticeSpecialCharsAndSecretNeverInArgv() throws {
        let harness = try TestHarness(name: "sec-write")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()

        let cli = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )

        // First write on absent item -> creates new item & prints stderr notice
        let sink1 = CapturingOutputSink()
        let secret1 = "go-keyring-base64:ZmFrZS10ZXN0LXZhbHVl"
        try cli.writeActiveSlot(Data(secret1.utf8), output: sink1)
        XCTAssertTrue(sink1.stderr.contains("created new item"), "expected created new item notice, got: \(sink1.stderr)")
        XCTAssertFalse(sink1.stderr.contains(secret1))
        XCTAssertEqual(try cli.readGenericPassword(service: "gemini", account: "antigravity"), Data(secret1.utf8))

        // Second write on existing item -> -U updates in-place, NO created new item notice
        // Covers printable ASCII special chars: single quote, space, $, backtick, backslash, double quote, ~
        let sink2 = CapturingOutputSink()
        let specialSecret = "it's a 'quoted' value with spaces $HOME `uname` \\backslash \"dbl\" ~!@#%^&*()_+-=[]{}|;:,.<>?/!"
        try cli.writeActiveSlot(Data(specialSecret.utf8), output: sink2)
        XCTAssertFalse(sink2.stderr.contains("created new item"), "update must not print created new item: \(sink2.stderr)")
        XCTAssertEqual(try cli.readGenericPassword(service: "gemini", account: "antigravity"), Data(specialSecret.utf8))

        // Verify argv.log and calls.log NEVER contain secrets, and writes used `-i`
        let argvText = readArgvLog(secDir)
        XCTAssertFalse(argvText.contains(secret1), "argv.log must never contain secret1")
        XCTAssertFalse(argvText.contains("ZmFrZS10ZXN0"), "argv.log must never contain secret fragment")
        XCTAssertFalse(argvText.contains(specialSecret), "argv.log must never contain specialSecret")
        XCTAssertFalse(argvText.contains("backslash"), "argv.log must never contain specialSecret fragment")

        let callsText = try String(contentsOf: secDir.appendingPathComponent("calls.log"), encoding: .utf8)
        XCTAssertFalse(callsText.contains(secret1))
        XCTAssertFalse(callsText.contains(specialSecret))
        XCTAssertFalse(callsText.contains("backslash"))

        let calls = try readCallsLog(secDir)
        let writeCalls = calls.filter { ($0["op"] as? String) == "add-generic-password" }
        XCTAssertEqual(writeCalls.count, 2)
        for call in writeCalls {
            XCTAssertEqual(call["argv"] as? [String], ["-i"])
            XCTAssertGreaterThan((call["stdin_len"] as? Int) ?? 0, 0)
            XCTAssertEqual(call["service"] as? String, "gemini")
            XCTAssertEqual(call["account"] as? String, "antigravity")
        }
    }

    // MARK: - 4. Non-ASCII / control chars / newline / invalid UTF-8 rejected without modifying keychain

    func testWriteRejectsControlCharsAndInvalidUTF8PreservingExistingSlot() throws {
        let harness = try TestHarness(name: "sec-reject-ctrl")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()

        let cli = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )

        let original = Data("go-keyring-base64:b3JpZ2luYWwtdmFsdWU=".utf8)
        try cli.writeGenericPassword(service: "gemini", account: "antigravity", value: original)
        let callsBefore = try readCallsLog(secDir).count

        let badPayloads: [Data] = [
            Data("line1\nline2".utf8),
            Data("line1\rline2".utf8),
            Data("null\0byte".utf8),
            Data("tab\tchar".utf8),
            Data("esc\u{001B}seq".utf8),
            Data("del\u{007F}char".utf8),
            Data("go-keyring-base64:中文測試".utf8),
            Data("{\"email\":\"中文測試\",\"refresh_token\":\"tok-zh\"}".utf8),
            Data("café-token".utf8),
            Data("emoji-🚀-token".utf8),
            Data("c1\u{0085}ctrl".utf8),
            Data("sep\u{2028}line".utf8),
            Data([0xFF, 0xFE, 0x80, 0x81])
        ]

        let sink = CapturingOutputSink()
        for bad in badPayloads {
            XCTAssertThrowsError(try cli.writeActiveSlot(bad, output: sink)) { error in
                guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                    XCTFail("Expected keychainFailure, got \(error)")
                    return
                }
                XCTAssertEqual(detail, "值含非 ASCII 可印字元")
                if let badStr = String(data: bad, encoding: .utf8) {
                    XCTAssertFalse(detail.contains(badStr))
                }
            }
            XCTAssertThrowsError(try cli.writeGenericPassword(service: "gemini", account: "antigravity", value: bad)) { error in
                guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                    XCTFail("Expected keychainFailure, got \(error)")
                    return
                }
                XCTAssertEqual(detail, "值含非 ASCII 可印字元")
            }
        }

        // Rejected before launching any subprocess (0 new calls, including 0 write calls)
        XCTAssertEqual(try readCallsLog(secDir).count, callsBefore)
        // Original value remains intact
        XCTAssertEqual(try cli.readGenericPassword(service: "gemini", account: "antigravity"), original)
    }

    // MARK: - 4b. Post-write readback verification (write-noop-exit0, write-truncate, read error, E2E use)

    func testWriteReadbackVerificationDetectsNoopTruncateReadErrorAndE2EUse() throws {
        let harness = try TestHarness(name: "sec-readback")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()

        let cliNormal = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )
        let original = makeBase64Credential(token: "tok-orig-readback-AAA")
        let candidate = makeBase64Credential(token: "tok-new-readback-BBB-should-fail")
        let origStr = String(decoding: original, as: UTF8.self)
        let candStr = String(decoding: candidate, as: UTF8.self)

        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: original)

        // 1) write-noop-exit0 on existing slot: writeGenericPassword & writeActiveSlot both throw, original preserved
        let cliNoop = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "write-noop-exit0"]
        )
        XCTAssertThrowsError(
            try cliNoop.writeGenericPassword(service: "gemini", account: "antigravity", value: candidate)
        ) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "寫入後讀回不一致")
            XCTAssertFalse(detail.contains(candStr))
            XCTAssertFalse(detail.contains(origStr))
        }
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), original)

        let sinkNoop = CapturingOutputSink()
        XCTAssertThrowsError(try cliNoop.writeActiveSlot(candidate, output: sinkNoop)) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "寫入後讀回不一致")
            XCTAssertFalse(detail.contains(candStr))
        }
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), original)

        // 2) write-noop-exit0 on absent slot: throws mismatch, slot stays nil, NO "created new item" notice
        let slotFile = secDir.appendingPathComponent("gemini__antigravity")
        try FileManager.default.removeItem(at: slotFile)
        let sinkAbsent = CapturingOutputSink()
        XCTAssertThrowsError(try cliNoop.writeActiveSlot(candidate, output: sinkAbsent)) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "寫入後讀回不一致")
        }
        XCTAssertFalse(sinkAbsent.stderr.contains("created new item"))
        XCTAssertNil(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"))

        // 3) write-truncate: fake-security stores only first half & exits 0 -> readback detects mismatch
        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: original)
        let cliTrunc = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "write-truncate"]
        )
        XCTAssertThrowsError(
            try cliTrunc.writeGenericPassword(service: "gemini", account: "antigravity", value: candidate)
        ) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "寫入後讀回不一致")
            XCTAssertFalse(detail.contains(candStr))
        }
        let expectedHalf = Data(candidate.prefix(candidate.count / 2))
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), expectedHalf)

        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: original)
        let sinkTrunc = CapturingOutputSink()
        XCTAssertThrowsError(try cliTrunc.writeActiveSlot(candidate, output: sinkTrunc)) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "寫入後讀回不一致")
            XCTAssertFalse(detail.contains(candStr))
        }
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), expectedHalf)

        // 4) Readback throws error (fail-read:36): writeGenericPassword converts to "寫入後讀回不一致" without value
        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: original)
        let cliFailRead = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "fail-read:36"]
        )
        XCTAssertThrowsError(
            try cliFailRead.writeGenericPassword(service: "gemini", account: "antigravity", value: candidate)
        ) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "寫入後讀回不一致")
            XCTAssertFalse(detail.contains(candStr))
        }

        // 5) End-to-end `use` under write-noop-exit0:
        //    exit 7 (liveWriteFailed), live slot unchanged, backup slots unchanged, journal cleared
        //    (rollback writes original under write-noop-exit0 and readback sees original == original).
        let now = ISODateCoding.parse("2026-11-22T03:30:00Z")!
        let secEnvNormal = ["FAKE_SECURITY_DIR": secDir.path]
        let secEnvNoop = ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "write-noop-exit0"]

        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: original)
        XCTAssertEqual(
            harness.runCLI(["save", "alice", "--security-bin", fakeSec.path], now: now, securityExtraEnv: secEnvNormal).exitCode,
            0
        )
        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: candidate)
        XCTAssertEqual(
            harness.runCLI(["save", "bob", "--security-bin", fakeSec.path], now: now, securityExtraEnv: secEnvNormal).exitCode,
            0
        )
        XCTAssertEqual(
            harness.runCLI(["use", "alice", "--no-verify", "--security-bin", fakeSec.path], now: now, securityExtraEnv: secEnvNormal).exitCode,
            0
        )
        let genBefore = try harness.makeStore().loadState().gen

        let useNoopRes = harness.runCLI(
            ["use", "bob", "--no-verify", "--security-bin", fakeSec.path],
            now: now,
            securityExtraEnv: secEnvNoop
        )
        XCTAssertEqual(useNoopRes.exitCode, AgySwapExitCode.liveWriteFailed)
        XCTAssertTrue(useNoopRes.stderr.contains("寫入後讀回不一致"), "stderr missing mismatch detail: \(useNoopRes.stderr)")
        XCTAssertFalse(useNoopRes.stderr.contains(candStr))
        XCTAssertFalse(useNoopRes.stderr.contains(origStr))
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), original)
        XCTAssertEqual(harness.readBackupSlot(account: "alice"), original)
        XCTAssertEqual(harness.readBackupSlot(account: "bob"), candidate)
        let stateAfter = try harness.makeStore().loadState()
        XCTAssertEqual(stateAfter.active, "alice")
        XCTAssertEqual(stateAfter.gen, genBefore)
        XCTAssertNil(try harness.makeStore().loadJournal(), "journal should be cleared because rollback readback matched original")
    }

    // MARK: - 4c. Interactive command line length limit (4000 bytes) & 96KB non-blocking read pipe

    func testWriteCommandLineLengthLimitAndLargeReadPipeNoDeadlock() throws {
        let harness = try TestHarness(name: "sec-cmd-limit")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()

        let cli = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )

        // 1) Exact boundary: commandLine.utf8.count == 4000 succeeds and roundtrips byte-for-byte.
        let emptyCmdOverhead = "add-generic-password -U -s 'gemini' -a 'antigravity' -w ''\n".utf8.count
        let prefix = "go-keyring-base64:"
        let maxValueLen = SecurityCLI.maxInteractiveCommandLineBytes - emptyCmdOverhead
        let exactLimitStr = prefix + String(repeating: "A", count: maxValueLen - prefix.utf8.count)
        let exactLimitData = Data(exactLimitStr.utf8)
        let builtExact = try SecurityCLI.buildAddCommandLine(
            service: "gemini",
            account: "antigravity",
            value: exactLimitData
        )
        XCTAssertEqual(builtExact.commandLine.utf8.count, SecurityCLI.maxInteractiveCommandLineBytes)

        let sinkExact = CapturingOutputSink()
        try cli.writeActiveSlot(exactLimitData, output: sinkExact)
        XCTAssertEqual(try cli.readGenericPassword(service: "gemini", account: "antigravity"), exactLimitData)

        // Single-quote expansion boundary: one `'` expands to `'\''` (+3 bytes), exact 4000 still passes.
        let exactQuotedStr = prefix + "'" + String(repeating: "B", count: maxValueLen - prefix.utf8.count - 4)
        let exactQuotedData = Data(exactQuotedStr.utf8)
        let builtQuoted = try SecurityCLI.buildAddCommandLine(
            service: "gemini",
            account: "antigravity",
            value: exactQuotedData
        )
        XCTAssertEqual(builtQuoted.commandLine.utf8.count, SecurityCLI.maxInteractiveCommandLineBytes)
        try cli.writeGenericPassword(service: "gemini", account: "antigravity", value: exactQuotedData)
        XCTAssertEqual(try cli.readGenericPassword(service: "gemini", account: "antigravity"), exactQuotedData)

        // 2) Over limit (4001 bytes, single-quote-expanded 4001 bytes, and 96KB): rejected with 0 calls, slot unchanged.
        let callsBeforeOver = try readCallsLog(secDir).count
        let over4001 = Data((exactLimitStr + "Z").utf8)
        let overQuoted4001 = Data((exactQuotedStr + "Z").utf8)
        let over96KB = Data(("go-keyring-base64:" + String(repeating: "QWJjZDEyMzQ=", count: 8000)).utf8)

        let sinkOver = CapturingOutputSink()
        for oversized in [over4001, overQuoted4001, over96KB] {
            XCTAssertThrowsError(
                try cli.writeGenericPassword(service: "gemini", account: "antigravity", value: oversized)
            ) { error in
                guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                    XCTFail("Expected keychainFailure, got \(error)")
                    return
                }
                XCTAssertEqual(detail, "值過長，拒絕經 security -i 寫入（上限 4000 bytes 命令列）")
            }
            XCTAssertThrowsError(try cli.writeActiveSlot(oversized, output: sinkOver)) { error in
                guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                    XCTFail("Expected keychainFailure, got \(error)")
                    return
                }
                XCTAssertEqual(detail, "值過長，拒絕經 security -i 寫入（上限 4000 bytes 命令列）")
            }
        }
        // Rejected before launching any subprocess (0 new calls, no write calls)
        XCTAssertEqual(try readCallsLog(secDir).count, callsBeforeOver)
        XCTAssertEqual(try cli.readGenericPassword(service: "gemini", account: "antigravity"), exactQuotedData)

        // 3) Read direction 96KB (> 64KB pipe buffer): verifies non-blocking stdout drain never deadlocks.
        let slotFile = secDir.appendingPathComponent("gemini__antigravity")
        try over96KB.write(to: slotFile, options: .atomic)
        let readLarge = try cli.readGenericPassword(service: "gemini", account: "antigravity")
        XCTAssertEqual(readLarge, over96KB)
    }

    // MARK: - 5. fail-write redaction & zero leak to stderr/stdout/swap.log

    func testFailWriteRedactsSecretAndPrefixesAndNeverLeaks() throws {
        let harness = try TestHarness(name: "sec-fail-write")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()

        let secret = "go-keyring-base64:ZmFrZS10ZXN0LXZhbHVl"
        let quotedSecret = "it's a very-secret-token-with-quotes-999"

        let cliFail = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "fail-write"]
        )

        for candidate in [secret, quotedSecret] {
            XCTAssertThrowsError(
                try cliFail.writeGenericPassword(service: "gemini", account: "antigravity", value: Data(candidate.utf8))
            ) { error in
                guard case AgySwapError.keychainFailure(let status, _, _, let detail) = error else {
                    XCTFail("Expected keychainFailure, got \(error)")
                    return
                }
                XCTAssertEqual(status, 1)
                XCTAssertLessThanOrEqual(detail.count, SecurityCLI.maxErrorDetailLength)
                XCTAssertTrue(detail.contains("<redacted>"), "detail should contain <redacted>, got: \(detail)")
                XCTAssertFalse(detail.contains(candidate), "detail leaked full secret: \(detail)")
                XCTAssertFalse(detail.contains(String(candidate.prefix(8))), "detail leaked 8-char prefix: \(detail)")
                let escaped = candidate.replacingOccurrences(of: "'", with: "'\\''")
                XCTAssertFalse(detail.contains(String(escaped.prefix(8))), "detail leaked escaped prefix: \(detail)")
            }
        }

        // Direct sanitizer check: truncated prefix (>= 8 chars) and >200-char stderr
        let longPreamble = String(repeating: "x", count: 210)
        let truncatedSecretPrefix = String(secret.prefix(12))
        let rawStderr = Data("err \(longPreamble) partial=\(truncatedSecretPrefix) end".utf8)
        let sanitized = SecurityCLI.sanitizeErrorDetail(
            stderr: rawStderr,
            secrets: [secret],
            fallback: "fallback"
        )
        XCTAssertLessThanOrEqual(sanitized.count, 200)
        XCTAssertTrue(sanitized.contains("<redacted>"), "sanitized long error should retain <redacted>: \(sanitized)")
        XCTAssertFalse(sanitized.contains(String(secret.prefix(8))))

        // Full CLI `use` with fail-write -> exit 7, original slot intact, zero leak in stdout/stderr/swap.log
        let now = ISODateCoding.parse("2026-11-22T02:00:00Z")!
        let cliNormal = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )
        let credA = makeBase64Credential(token: "tok-alpha-SECRET-111111")
        let credB = makeBase64Credential(token: "tok-beta-SECRET-222222")
        let credAStr = String(decoding: credA, as: UTF8.self)
        let credBStr = String(decoding: credB, as: UTF8.self)

        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: credA)
        XCTAssertEqual(
            harness.runCLI(["save", "alice", "--security-bin", fakeSec.path], now: now, securityExtraEnv: ["FAKE_SECURITY_DIR": secDir.path]).exitCode,
            0
        )
        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: credB)
        XCTAssertEqual(
            harness.runCLI(["save", "bob", "--security-bin", fakeSec.path], now: now, securityExtraEnv: ["FAKE_SECURITY_DIR": secDir.path]).exitCode,
            0
        )

        // Now fail-write when switching bob -> alice
        let res = harness.runCLI(
            ["use", "alice", "--no-verify", "--security-bin", fakeSec.path],
            now: now,
            securityExtraEnv: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "fail-write"]
        )
        XCTAssertEqual(res.exitCode, AgySwapExitCode.liveWriteFailed)
        XCTAssertTrue(res.stderr.contains("<redacted>"), "stderr should show redacted error: \(res.stderr)")

        let swapLogText = harness.readSwapLogLines().joined(separator: "\n")
        for blob in [res.stdout, res.stderr, swapLogText, readArgvLog(secDir)] {
            XCTAssertFalse(blob.contains(credAStr), "secret A leaked")
            XCTAssertFalse(blob.contains(credBStr), "secret B leaked")
            XCTAssertFalse(blob.contains("tok-alpha-SECRET"), "token A leaked")
            XCTAssertFalse(blob.contains("tok-beta-SECRET"), "token B leaked")
        }
        // Live slot still holds credB untouched
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), credB)
    }

    // MARK: - 6. Hang timeout (SIGTERM + 2s SIGKILL fallback), no lingering PID, slot unchanged

    func testHangTimeoutKillsChildReapsPidAndPreservesOriginalValue() throws {
        let harness = try TestHarness(name: "sec-hang")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()

        // Warm up fake-security and write initial active slot value.
        let cliNormal = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )
        let original = makeBase64Credential(token: "tok-original-before-hang")
        try cliNormal.writeGenericPassword(service: "gemini", account: "antigravity", value: original)

        // Case A: standard hang (killed on SIGTERM) via CLI --security-timeout
        let hangPidURL = secDir.appendingPathComponent("hang.pid")
        try? FileManager.default.removeItem(at: hangPidURL)

        let cliHang = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 0.8,
            sigkillGraceSeconds: 2.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "hang"]
        )
        XCTAssertThrowsError(
            try cliHang.writeGenericPassword(
                service: "gemini",
                account: "antigravity",
                value: makeBase64Credential(token: "tok-new-should-not-write")
            )
        ) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "security 逾時")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: hangPidURL.path), "hang.pid should have been recorded")
        let hangPidStr = try String(contentsOf: hangPidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let hangPID = try XCTUnwrap(Int32(hangPidStr))
        XCTAssertGreaterThan(hangPID, 0)
        XCTAssertTrue(waitForProcessDead(pid: hangPID, timeout: 2.0), "hanging security pid \(hangPID) must be dead and reaped")
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), original)

        // Case B: hang-ignore-term -> SIGTERM ignored, SIGKILL after grace kills & reaps child
        try? FileManager.default.removeItem(at: hangPidURL)
        let cliHangIgnore = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 0.5,
            sigkillGraceSeconds: 0.4,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path, "FAKE_SECURITY_MODE": "hang-ignore-term"]
        )
        let start = Date()
        XCTAssertThrowsError(
            try cliHangIgnore.readGenericPassword(service: "gemini", account: "antigravity")
        ) { error in
            guard case AgySwapError.keychainFailure(_, _, _, let detail) = error else {
                XCTFail("Expected keychainFailure, got \(error)")
                return
            }
            XCTAssertEqual(detail, "security 逾時")
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 0.8, "should wait timeout + sigkill grace before SIGKILL")

        let hangPid2Str = try String(contentsOf: hangPidURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let hangPID2 = try XCTUnwrap(Int32(hangPid2Str))
        XCTAssertTrue(waitForProcessDead(pid: hangPID2, timeout: 2.0), "SIGTERM-ignoring pid \(hangPID2) must be killed by SIGKILL")
        XCTAssertEqual(try cliNormal.readGenericPassword(service: "gemini", account: "antigravity"), original)
    }

    // MARK: - Environment isolation & production CLI flag rejection

    func testChildEnvironmentOnlyPassesPathHomeLang() throws {
        let harness = try TestHarness(name: "sec-env")
        defer { harness.cleanup() }

        let probeKey = "AGY_SWAP_ENV_LEAK_PROBE"
        setenv(probeKey, "super-secret-env-value", 1)
        defer { unsetenv(probeKey) }

        // 1. Direct verification of exact envp array constructed for posix_spawn.
        let dumpEnvScript = try makeExecutableScript(
            in: harness.rootDir,
            name: "dump-env-sec",
            content: """
            #!/bin/sh
            /usr/bin/env | /usr/bin/sort | /usr/bin/tr '\\n' '|'
            printf '\\n'
            """
        )

        let cli = SecurityCLI(executablePath: dumpEnvScript.path, timeout: 10.0)
        let rawEnvList = cli.buildChildEnvironment()
        var directEnv: [String: String] = [:]
        for entry in rawEnvList {
            if let eq = entry.firstIndex(of: "=") {
                directEnv[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
            }
        }
        XCTAssertEqual(directEnv["PATH"], "/usr/bin:/bin")
        XCTAssertNil(directEnv[probeKey], "posix_spawn envp must not inherit arbitrary env vars")
        let exactAllowedKeys: Set<String> = ["PATH", "HOME", "LANG"]
        for key in directEnv.keys {
            XCTAssertTrue(exactAllowedKeys.contains(key), "unexpected key in posix_spawn envp: \(key)")
        }

        // 2. End-to-end verification via /bin/sh child (avoids /usr/bin/python3 xcrun shim env vars).
        let data = try XCTUnwrap(try cli.readGenericPassword(service: "gemini", account: "antigravity"))
        let text = String(decoding: data, as: UTF8.self)
        var childEnv: [String: String] = [:]
        for entry in text.split(separator: "|") where !entry.isEmpty {
            if let eq = entry.firstIndex(of: "=") {
                childEnv[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
            }
        }

        XCTAssertEqual(childEnv["PATH"], "/usr/bin:/bin")
        XCTAssertNil(childEnv[probeKey], "child must not inherit arbitrary environment variables")
        // /bin/sh itself sets PWD, SHLVL, and _.
        let shellAllowedKeys: Set<String> = ["PATH", "HOME", "LANG", "PWD", "SHLVL", "_"]
        for key in childEnv.keys {
            XCTAssertTrue(shellAllowedKeys.contains(key), "unexpected env key inherited by child: \(key)")
        }
    }

    func testProductionCLIRejectsSecurityBinAndTimeout() throws {
        let harness = try TestHarness(name: "sec-prod-flags")
        defer { harness.cleanup() }

        for badArgs in [
            ["status", "--security-bin", "/tmp/fake-security"],
            ["status", "--security-bin=/tmp/fake-security"],
            ["status", "--security-timeout", "5"],
            ["status", "--security-timeout=5s"]
        ] {
            let res = harness.runCLI(badArgs, buildMode: .production, includeTestDirFlag: false)
            XCTAssertEqual(res.exitCode, AgySwapExitCode.invalidArguments, "production must reject \(badArgs)")
        }

        // Testing mode rejects empty --security-bin and invalid --security-timeout
        XCTAssertEqual(harness.runCLI(["status", "--security-bin", ""]).exitCode, AgySwapExitCode.invalidArguments)
        XCTAssertEqual(harness.runCLI(["status", "--security-timeout", "0"]).exitCode, AgySwapExitCode.invalidArguments)
        XCTAssertEqual(harness.runCLI(["status", "--security-timeout", "-2"]).exitCode, AgySwapExitCode.invalidArguments)
        XCTAssertEqual(harness.runCLI(["status", "--security-timeout", "bogus"]).exitCode, AgySwapExitCode.invalidArguments)
    }

    // MARK: - 7. End-to-end via --security-bin: use A->B->A x3, 4.12 verify, rollback, switch-for

    func testEndToEndUseRoundtripVerifyRollbackAndSwitchForWithFakeSecurity() throws {
        let harness = try TestHarness(name: "sec-e2e")
        defer { harness.cleanup() }
        let secDir = try makeSecurityDir(harness)
        let fakeSec = try fakeSecurityURL()
        let now = ISODateCoding.parse("2026-11-22T02:30:00Z")!

        let credAlice = makeBase64Credential(token: "tok-e2e-alice-secret", email: "alice@example.com")
        let credBob = makeBase64Credential(token: "tok-e2e-bob-secret", email: "bob@example.com")

        let cliSec = SecurityCLI(
            executablePath: fakeSec.path,
            timeout: 10.0,
            extraEnvironment: ["FAKE_SECURITY_DIR": secDir.path]
        )

        // Fake agy verifier script controlled by a mode file
        let agyModeFile = harness.rootDir.appendingPathComponent("agy-verify-mode.txt")
        try "pass".write(to: agyModeFile, atomically: true, encoding: .utf8)
        let fakeAgy = try makeExecutableScript(
            in: harness.rootDir,
            name: "fake-agy-e2e",
            content: """
            #!/bin/sh
            mode="$(cat "\(agyModeFile.path)" 2>/dev/null || echo pass)"
            if [ "$mode" = "auth-fail" ]; then
                echo "Authentication required" >&2
                exit 1
            fi
            printf 'Gemini Models\\tWeekly Limit Remaining\\t85%%\\t2026-11-28T00:00:00Z\\n'
            exit 0
            """
        )

        let secEnv = ["FAKE_SECURITY_DIR": secDir.path]

        // Save alice & bob
        try cliSec.writeGenericPassword(service: "gemini", account: "antigravity", value: credAlice)
        XCTAssertEqual(
            harness.runCLI(["save", "alice", "--security-bin", fakeSec.path], now: now, securityExtraEnv: secEnv).exitCode,
            0
        )
        try cliSec.writeGenericPassword(service: "gemini", account: "antigravity", value: credBob)
        XCTAssertEqual(
            harness.runCLI(["save", "bob", "--security-bin", fakeSec.path], now: now, securityExtraEnv: secEnv).exitCode,
            0
        )
        // Start from alice
        XCTAssertEqual(
            harness.runCLI(
                ["use", "alice", "--agy-bin", fakeAgy.path, "--verify-retry-delay", "10ms", "--security-bin", fakeSec.path],
                now: now,
                securityExtraEnv: secEnv
            ).exitCode,
            0
        )
        XCTAssertEqual(try cliSec.readGenericPassword(service: "gemini", account: "antigravity"), credAlice)

        // 3 roundtrips: alice -> bob -> alice (x3) with 4.12 verification enabled
        for round in 1...3 {
            let toBob = harness.runCLI(
                ["use", "bob", "--agy-bin", fakeAgy.path, "--verify-retry-delay", "10ms", "--security-bin", fakeSec.path],
                now: now,
                securityExtraEnv: secEnv
            )
            XCTAssertEqual(toBob.exitCode, 0, "round \(round) alice->bob failed: \(toBob.stderr)")
            XCTAssertEqual(
                try cliSec.readGenericPassword(service: "gemini", account: "antigravity"),
                harness.readBackupSlot(account: "bob")
            )

            let toAlice = harness.runCLI(
                ["use", "alice", "--agy-bin", fakeAgy.path, "--verify-retry-delay", "10ms", "--security-bin", fakeSec.path],
                now: now,
                securityExtraEnv: secEnv
            )
            XCTAssertEqual(toAlice.exitCode, 0, "round \(round) bob->alice failed: \(toAlice.stderr)")
            XCTAssertEqual(
                try cliSec.readGenericPassword(service: "gemini", account: "antigravity"),
                harness.readBackupSlot(account: "alice")
            )
        }

        // 4.12 verification auth failure -> rolls back to alice (exit 13)
        try "auth-fail".write(to: agyModeFile, atomically: true, encoding: .utf8)
        let verifyFail = harness.runCLI(
            ["use", "bob", "--agy-bin", fakeAgy.path, "--verify-retry-delay", "10ms", "--security-bin", fakeSec.path],
            now: now,
            securityExtraEnv: secEnv
        )
        XCTAssertEqual(verifyFail.exitCode, AgySwapExitCode.verifyFailed)
        XCTAssertEqual(try cliSec.readGenericPassword(service: "gemini", account: "antigravity"), credAlice)
        XCTAssertEqual(try harness.makeStore().loadState().active, "alice")

        // Step 7 readback mismatch -> rolls back to alice (exit 7)
        try "pass".write(to: agyModeFile, atomically: true, encoding: .utf8)
        try harness.writeInject(InjectConfig(liveReadbackMismatch: true))
        let mismatchRes = harness.runCLI(
            ["use", "bob", "--agy-bin", fakeAgy.path, "--verify-retry-delay", "10ms", "--security-bin", fakeSec.path],
            now: now,
            securityExtraEnv: secEnv
        )
        XCTAssertEqual(mismatchRes.exitCode, AgySwapExitCode.liveWriteFailed)
        XCTAssertEqual(try cliSec.readGenericPassword(service: "gemini", account: "antigravity"), credAlice)
        XCTAssertNil(try harness.makeStore().loadJournal())
        harness.clearInject()

        // switch-for gemini (mark alice exhausted -> switches to bob)
        let currentGen = try harness.makeStore().loadState().gen
        XCTAssertEqual(
            harness.runCLI(["mark", "gemini", "--account", "alice", "--gen", "\(currentGen)", "--security-bin", fakeSec.path], now: now, securityExtraEnv: secEnv).exitCode,
            0
        )
        let swRes = harness.runCLI(
            ["switch-for", "gemini", "--from-gen", "\(currentGen)", "--agy-bin", fakeAgy.path, "--verify-retry-delay", "10ms", "--security-bin", fakeSec.path],
            now: now,
            securityExtraEnv: secEnv
        )
        XCTAssertEqual(swRes.exitCode, 0, "switch-for failed: \(swRes.stderr)")
        XCTAssertEqual(try cliSec.readGenericPassword(service: "gemini", account: "antigravity"), credBob)
        XCTAssertEqual(try harness.makeStore().loadState().active, "bob")

        // Verify calls.log ONLY ever touched gemini/antigravity (never agy-swap backup slots!)
        let calls = try readCallsLog(secDir)
        XCTAssertGreaterThan(calls.count, 10)
        for call in calls {
            XCTAssertEqual(call["service"] as? String, "gemini", "backup slot must never use security: \(call)")
            XCTAssertEqual(call["account"] as? String, "antigravity", "only antigravity allowed: \(call)")
        }

        // Verify zero secret leakage in argv.log and calls.log
        let argvLog = readArgvLog(secDir)
        let callsRaw = try String(contentsOf: secDir.appendingPathComponent("calls.log"), encoding: .utf8)
        let aliceStr = String(decoding: credAlice, as: UTF8.self)
        let bobStr = String(decoding: credBob, as: UTF8.self)
        for logBlob in [argvLog, callsRaw] {
            XCTAssertFalse(logBlob.contains(aliceStr))
            XCTAssertFalse(logBlob.contains(bobStr))
            XCTAssertFalse(logBlob.contains("tok-e2e-alice"))
            XCTAssertFalse(logBlob.contains("tok-e2e-bob"))
        }
    }
}
