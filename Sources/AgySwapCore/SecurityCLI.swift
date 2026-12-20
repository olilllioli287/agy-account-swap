import Darwin
import Foundation

/// Interacts with macOS `/usr/bin/security` (or a test double in test builds) for generic password items.
/// Keeps secrets out of argv, environment variables, temp files, and error messages.
public final class SecurityCLI {
    public static let defaultTimeoutSeconds: TimeInterval = 120.0
    public static let defaultSigkillGraceSeconds: TimeInterval = 2.0
    public static let itemNotFoundExitCode: Int32 = 44
    public static let internalErrorStatus: Int32 = -1
    public static let invalidReadOutputStatus: Int32 = -2
    public static let maxErrorDetailLength = 200
    public static let maxInteractiveCommandLineBytes = 4000
    private static let maxCapturedBytes = 1024 * 1024

    public let executablePath: String
    public let timeout: TimeInterval
    public let sigkillGraceSeconds: TimeInterval
    private let extraEnvironment: [String: String]

    public init(
        executablePath: String,
        timeout: TimeInterval = SecurityCLI.defaultTimeoutSeconds,
        sigkillGraceSeconds: TimeInterval = SecurityCLI.defaultSigkillGraceSeconds,
        extraEnvironment: [String: String] = [:]
    ) {
        self.executablePath = executablePath
        self.timeout = timeout
        self.sigkillGraceSeconds = sigkillGraceSeconds
        self.extraEnvironment = extraEnvironment
    }

    /// Extracts only `FAKE_SECURITY_*` environment variables for test-mode forwarding.
    public static func testForwardedEnvironment(
        from environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var forwarded: [String: String] = [:]
        for (key, value) in environment where key.hasPrefix("FAKE_SECURITY_") {
            forwarded[key] = value
        }
        return forwarded
    }

    /// Reads a generic password via `<security> find-generic-password -s <service> -a <account> -w`.
    /// Returns `nil` when security exits with 44 (`errSecItemNotFound`).
    public func readGenericPassword(service: String, account: String) throws -> Data? {
        guard !Self.containsDisallowedControlCharacters(service),
              !Self.containsDisallowedControlCharacters(account) else {
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "service 或 account 含非法控制字元"
            )
        }

        let result = try runProcess(
            arguments: ["find-generic-password", "-s", service, "-a", account, "-w"],
            stdinData: nil,
            service: service,
            account: account
        )

        if result.timedOut {
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "security 逾時"
            )
        }

        if result.exitCode == Self.itemNotFoundExitCode {
            return nil
        }

        guard result.exitCode == 0 else {
            let outputSecrets: [String]
            if let outStr = String(data: result.stdout, encoding: .utf8), !outStr.isEmpty {
                let trimmed = outStr.hasSuffix("\n") ? String(outStr.dropLast()) : outStr
                outputSecrets = trimmed.isEmpty ? [] : [trimmed]
            } else {
                outputSecrets = []
            }
            let detail = Self.sanitizeErrorDetail(
                stderr: result.stderr,
                stdout: Data(),
                secrets: outputSecrets,
                fallback: result.signal != nil
                    ? "security terminated by signal \(result.signal!)"
                    : "security exited with status \(result.exitCode)"
            )
            throw AgySwapError.keychainFailure(
                status: result.exitCode,
                service: service,
                account: account,
                detail: detail
            )
        }

        if result.stdoutTruncated {
            throw AgySwapError.keychainFailure(
                status: Self.invalidReadOutputStatus,
                service: service,
                account: account,
                detail: "security 回傳資料超過上限，拒絕視為憑證"
            )
        }

        var valueData = result.stdout
        if valueData.last == 0x0A {
            valueData.removeLast()
        }

        guard let valueString = String(data: valueData, encoding: .utf8) else {
            throw AgySwapError.keychainFailure(
                status: Self.invalidReadOutputStatus,
                service: service,
                account: account,
                detail: "security 回傳非合法 UTF-8 資料，拒絕視為憑證"
            )
        }

        if Self.containsDisallowedControlCharacters(valueString) {
            throw AgySwapError.keychainFailure(
                status: Self.invalidReadOutputStatus,
                service: service,
                account: account,
                detail: "security 回傳含控制字元或多行資料，拒絕視為憑證"
            )
        }

        if Self.looksLikeHexEncodedOutput(valueString) {
            throw AgySwapError.keychainFailure(
                status: Self.invalidReadOutputStatus,
                service: service,
                account: account,
                detail: "security 回傳十六進位編碼資料，拒絕視為純文字憑證"
            )
        }

        return valueData
    }

    /// Writes or updates a generic password via `<security> -i`, passing the secret strictly through stdin.
    /// Enforces printable ASCII values (`0x20...0x7E`), caps the interactive command line at 4000 bytes,
    /// and verifies the write byte-for-byte via `readGenericPassword` on the same instance.
    public func writeGenericPassword(service: String, account: String, value: Data) throws {
        let (valueString, commandLine) = try Self.buildAddCommandLine(
            service: service,
            account: account,
            value: value
        )
        let stdinData = Data(commandLine.utf8)

        let result = try runProcess(
            arguments: ["-i"],
            stdinData: stdinData,
            service: service,
            account: account
        )

        if result.timedOut {
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "security 逾時"
            )
        }

        guard result.exitCode == 0 else {
            let escapedBody = valueString.replacingOccurrences(of: "'", with: "'\\''")
            let secrets = [escapedBody, valueString]
            let detail = Self.sanitizeErrorDetail(
                stderr: result.stderr,
                stdout: result.stdout,
                secrets: secrets,
                fallback: result.signal != nil
                    ? "security terminated by signal \(result.signal!)"
                    : "security exited with status \(result.exitCode)"
            )
            throw AgySwapError.keychainFailure(
                status: result.exitCode,
                service: service,
                account: account,
                detail: detail
            )
        }

        // `security -i` exit 0 does not guarantee the inner `add-generic-password` succeeded;
        // read back through this same SecurityCLI instance and verify byte-for-byte equality.
        let readBack: Data?
        do {
            readBack = try readGenericPassword(service: service, account: account)
        } catch {
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "寫入後讀回不一致"
            )
        }
        guard readBack == value else {
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "寫入後讀回不一致"
            )
        }
    }

    /// Writes the active keychain slot (`gemini/antigravity`) via `security -i`, preserving the
    /// stderr notice when creating a previously absent item.
    public func writeActiveSlot(_ data: Data, output: OutputSink) throws {
        // Validate value and interactive command line length before launching any subprocess
        // so invalid or oversized values are rejected with 0 calls.
        _ = try Self.buildAddCommandLine(
            service: KeychainSlot.activeService,
            account: KeychainSlot.activeAccount,
            value: data
        )

        let existedBefore: Bool
        do {
            existedBefore = try readGenericPassword(
                service: KeychainSlot.activeService,
                account: KeychainSlot.activeAccount
            ) != nil
        } catch AgySwapError.keychainFailure(let status, _, _, _) where status == Self.invalidReadOutputStatus {
            // Item exists in the keychain (security returned exit 0) but held hex/multiline/non-UTF-8 data.
            existedBefore = true
        }

        try writeGenericPassword(
            service: KeychainSlot.activeService,
            account: KeychainSlot.activeAccount,
            value: data
        )

        if !existedBefore {
            output.writeStderr(
                "agy-swap: active keychain slot (\(KeychainSlot.activeService)/\(KeychainSlot.activeAccount)) did not exist; created new item\n"
            )
        }
    }

    // MARK: - Validation & Sanitization Helpers

    public static func validateValueForWrite(_ value: Data, service: String, account: String) throws -> String {
        guard let valueString = String(data: value, encoding: .utf8),
              value.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            throw AgySwapError.keychainFailure(
                status: internalErrorStatus,
                service: service,
                account: account,
                detail: "值含非 ASCII 可印字元"
            )
        }
        return valueString
    }

    public static func buildAddCommandLine(
        service: String,
        account: String,
        value: Data
    ) throws -> (valueString: String, commandLine: String) {
        guard !containsDisallowedControlCharacters(service),
              !containsDisallowedControlCharacters(account) else {
            throw AgySwapError.keychainFailure(
                status: internalErrorStatus,
                service: service,
                account: account,
                detail: "service 或 account 含非法控制字元，拒絕經 security 寫入"
            )
        }

        let valueString = try validateValueForWrite(value, service: service, account: account)

        let quotedService = shellSingleQuote(service)
        let quotedAccount = shellSingleQuote(account)
        let quotedValue = shellSingleQuote(valueString)
        let commandLine = "add-generic-password -U -s \(quotedService) -a \(quotedAccount) -w \(quotedValue)\n"

        guard commandLine.utf8.count <= maxInteractiveCommandLineBytes else {
            throw AgySwapError.keychainFailure(
                status: internalErrorStatus,
                service: service,
                account: account,
                detail: "值過長，拒絕經 security -i 寫入（上限 4000 bytes 命令列）"
            )
        }

        return (valueString, commandLine)
    }

    public static func shellSingleQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func containsDisallowedControlCharacters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) || v == 0x2028 || v == 0x2029 {
                return true
            }
            if scalar.properties.generalCategory == .control {
                return true
            }
        }
        return false
    }

    /// macOS `/usr/bin/security find-generic-password -w` prints raw bytes as an even-length
    /// hexadecimal string whenever the stored password contains non-printable bytes.
    public static func looksLikeHexEncodedOutput(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count >= 2, bytes.count.isMultiple(of: 2) else {
            return false
        }
        return bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || // 0-9
            (b >= 0x61 && b <= 0x66) || // a-f
            (b >= 0x41 && b <= 0x46)    // A-F
        }
    }

    /// Cleans stderr/stdout for error details: redacts full secret values and any prefix >= 8 chars
    /// into `<redacted>`, collapses newlines, and caps total length at 200 characters.
    public static func sanitizeErrorDetail(
        stderr: Data,
        stdout: Data = Data(),
        secrets: [String],
        fallback: String
    ) -> String {
        let normalize: (Data) -> String = { data in
            guard !data.isEmpty else { return "" }
            let raw = String(decoding: data, as: UTF8.self)
            var out = ""
            out.reserveCapacity(raw.count)
            var lastWasSpace = false
            for scalar in raw.unicodeScalars {
                if scalar == "\r" || scalar == "\n" || scalar == "\t" {
                    if !lastWasSpace {
                        out.append(" ")
                        lastWasSpace = true
                    }
                } else if scalar.value < 0x20 || scalar.value == 0x7F {
                    continue
                } else {
                    out.unicodeScalars.append(scalar)
                    lastWasSpace = (scalar == " ")
                }
            }
            return out.trimmingCharacters(in: .whitespaces)
        }

        var text = normalize(stderr)
        if text.isEmpty {
            text = normalize(stdout)
        }
        if text.isEmpty {
            return String(fallback.prefix(maxErrorDetailLength))
        }

        let redactedToken = "<redacted>"
        var uniqueSecrets: [String] = []
        var seen: Set<String> = []
        for s in secrets where !s.isEmpty {
            if seen.insert(s).inserted {
                uniqueSecrets.append(s)
            }
        }
        uniqueSecrets.sort { $0.count > $1.count }

        var didRedact = false

        // Pass 1: exact full secret occurrences (covers short secrets < 8 chars too).
        for secret in uniqueSecrets {
            if text.contains(secret) {
                text = text.replacingOccurrences(of: secret, with: redactedToken)
                didRedact = true
            }
        }

        // Pass 2: any prefix of length >= 8 (e.g. if stderr truncated the echoed value).
        for secret in uniqueSecrets where secret.count >= 8 {
            let prefix8 = String(secret.prefix(8))
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: prefix8, options: [], range: searchStart..<text.endIndex) {
                var matchEnd = range.upperBound
                var secretIdx = secret.index(secret.startIndex, offsetBy: 8)
                while matchEnd < text.endIndex && secretIdx < secret.endIndex && text[matchEnd] == secret[secretIdx] {
                    matchEnd = text.index(after: matchEnd)
                    secretIdx = secret.index(after: secretIdx)
                }
                text.replaceSubrange(range.lowerBound..<matchEnd, with: redactedToken)
                didRedact = true
                let nextOffset = text.distance(from: text.startIndex, to: range.lowerBound) + redactedToken.count
                searchStart = text.index(text.startIndex, offsetBy: min(nextOffset, text.count))
            }
        }

        if text.count > maxErrorDetailLength {
            var truncated = String(text.prefix(maxErrorDetailLength))
            // Avoid leaving a half-truncated "<redacted>" token at the end.
            if let openBracket = truncated.lastIndex(of: "<") {
                let tail = String(truncated[openBracket...])
                if redactedToken.hasPrefix(tail) && tail != redactedToken {
                    truncated = String(truncated[..<openBracket])
                }
            }
            if didRedact && !truncated.contains(redactedToken) {
                let suffix = "... " + redactedToken
                let keep = max(0, maxErrorDetailLength - suffix.count)
                truncated = String(truncated.prefix(keep)) + suffix
            }
            text = truncated
        }

        return text
    }

    // MARK: - Subprocess Execution

    private struct ProcessResult {
        var exitCode: Int32
        var signal: Int32?
        var stdout: Data
        var stderr: Data
        var stdoutTruncated: Bool
        var timedOut: Bool
    }

    internal func buildChildEnvironment() -> [String] {
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin"
        ]
        let currentEnv = ProcessInfo.processInfo.environment
        if let home = currentEnv["HOME"] {
            env["HOME"] = home
        }
        if let lang = currentEnv["LANG"] {
            env["LANG"] = lang
        }
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        return env.keys.sorted().map { "\($0)=\(env[$0]!)" }
    }

    private func runProcess(
        arguments: [String],
        stdinData: Data?,
        service: String,
        account: String
    ) throws -> ProcessResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        var inPipe: [Int32] = [-1, -1]
        var devNull: Int32 = -1

        guard Darwin.pipe(&outPipe) == 0 else {
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "建立 stdout pipe 失敗（errno \(errno)）"
            )
        }
        guard Darwin.pipe(&errPipe) == 0 else {
            Darwin.close(outPipe[0])
            Darwin.close(outPipe[1])
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "建立 stderr pipe 失敗（errno \(errno)）"
            )
        }

        if stdinData != nil {
            guard Darwin.pipe(&inPipe) == 0 else {
                for fd in outPipe + errPipe { Darwin.close(fd) }
                throw AgySwapError.keychainFailure(
                    status: Self.internalErrorStatus,
                    service: service,
                    account: account,
                    detail: "建立 stdin pipe 失敗（errno \(errno)）"
                )
            }
        } else {
            devNull = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
            guard devNull >= 0 else {
                for fd in outPipe + errPipe { Darwin.close(fd) }
                throw AgySwapError.keychainFailure(
                    status: Self.internalErrorStatus,
                    service: service,
                    account: account,
                    detail: "無法開啟 /dev/null（errno \(errno)）"
                )
            }
        }

        func closeAllInitialFDs() {
            for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1], inPipe[0], inPipe[1], devNull] where fd >= 0 {
                Darwin.close(fd)
            }
        }

        for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1], inPipe[0], inPipe[1]] where fd >= 0 {
            _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        for nbFD in [outPipe[0], errPipe[0], inPipe[1]] where nbFD >= 0 {
            let flags = Darwin.fcntl(nbFD, F_GETFL)
            if flags != -1 {
                _ = Darwin.fcntl(nbFD, F_SETFL, flags | O_NONBLOCK)
            }
        }
        if inPipe[1] >= 0 {
            // Prevent SIGPIPE if child exits before reading stdin.
            _ = Darwin.fcntl(inPipe[1], F_SETNOSIGPIPE, 1)
        }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            closeAllInitialFDs()
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "posix_spawn_file_actions_init 失敗"
            )
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        let childStdinFD = stdinData != nil ? inPipe[0] : devNull
        _ = posix_spawn_file_actions_adddup2(&fileActions, childStdinFD, STDIN_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            closeAllInitialFDs()
            throw AgySwapError.keychainFailure(
                status: Self.internalErrorStatus,
                service: service,
                account: account,
                detail: "posix_spawnattr_init 失敗"
            )
        }
        defer { posix_spawnattr_destroy(&attr) }

        let spawnFlags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        _ = posix_spawnattr_setflags(&attr, spawnFlags)
        _ = posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executablePath] + arguments
        var argvPtrs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argvPtrs.append(nil)
        defer {
            for ptr in argvPtrs {
                if let ptr { free(ptr) }
            }
        }

        let envStrings = buildChildEnvironment()
        var envPtrs: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envPtrs.append(nil)
        defer {
            for ptr in envPtrs {
                if let ptr { free(ptr) }
            }
        }

        var childPID: pid_t = 0
        let spawnRC = executablePath.withCString { pathPtr in
            argvPtrs.withUnsafeMutableBufferPointer { argvBuf in
                envPtrs.withUnsafeMutableBufferPointer { envBuf in
                    Darwin.posix_spawn(&childPID, pathPtr, &fileActions, &attr, argvBuf.baseAddress, envBuf.baseAddress)
                }
            }
        }

        if devNull >= 0 { Darwin.close(devNull) }
        if inPipe[0] >= 0 { Darwin.close(inPipe[0]) }
        Darwin.close(outPipe[1])
        Darwin.close(errPipe[1])

        var inWriteFD = inPipe[1]
        var outReadFD = outPipe[0]
        var errReadFD = errPipe[0]
        defer {
            if inWriteFD >= 0 { Darwin.close(inWriteFD) }
            if outReadFD >= 0 { Darwin.close(outReadFD) }
            if errReadFD >= 0 { Darwin.close(errReadFD) }
        }

        guard spawnRC == 0, childPID > 0 else {
            throw AgySwapError.keychainFailure(
                status: spawnRC,
                service: service,
                account: account,
                detail: "無法啟動 security 執行檔（errno \(spawnRC)）"
            )
        }

        let payload = stdinData ?? Data()
        var stdinOffset = 0
        if inWriteFD >= 0 && payload.isEmpty {
            Darwin.close(inWriteFD)
            inWriteFD = -1
        }

        var outData = Data()
        var errData = Data()
        var stdoutTruncated = false
        var waitStatus: Int32 = 0
        var childReaped = false
        var timedOut = false
        var sigtermSent = false
        var sigkillDeadline: Date?
        var postExitDrainDeadline: Date?
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        var readBuffer = [UInt8](repeating: 0, count: 4096)

        func pumpStdin() {
            guard inWriteFD >= 0 else { return }
            payload.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                while inWriteFD >= 0 && stdinOffset < payload.count {
                    let remaining = payload.count - stdinOffset
                    let written = Darwin.write(inWriteFD, base.advanced(by: stdinOffset), remaining)
                    if written > 0 {
                        stdinOffset += written
                        if stdinOffset >= payload.count {
                            Darwin.close(inWriteFD)
                            inWriteFD = -1
                            break
                        }
                        continue
                    }
                    if written < 0 && errno == EINTR {
                        continue
                    }
                    if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break
                    }
                    // EPIPE or closed reader: stop writing cleanly.
                    Darwin.close(inWriteFD)
                    inWriteFD = -1
                    break
                }
            }
        }

        func drainFD(_ fd: inout Int32, into storage: inout Data, truncatedFlag: inout Bool) {
            guard fd >= 0 else { return }
            while true {
                let n = Darwin.read(fd, &readBuffer, readBuffer.count)
                if n > 0 {
                    if storage.count < Self.maxCapturedBytes {
                        let remaining = Self.maxCapturedBytes - storage.count
                        let take = min(n, remaining)
                        storage.append(contentsOf: readBuffer[..<take])
                        if take < n {
                            truncatedFlag = true
                        }
                    } else {
                        truncatedFlag = true
                    }
                    continue
                }
                if n == 0 {
                    Darwin.close(fd)
                    fd = -1
                    return
                }
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                Darwin.close(fd)
                fd = -1
                return
            }
        }

        var dummyErrTruncated = false

        while true {
            var pollFDs: [pollfd] = []
            if inWriteFD >= 0 {
                pollFDs.append(pollfd(fd: inWriteFD, events: Int16(POLLOUT), revents: 0))
            }
            if outReadFD >= 0 {
                pollFDs.append(pollfd(fd: outReadFD, events: Int16(POLLIN), revents: 0))
            }
            if errReadFD >= 0 {
                pollFDs.append(pollfd(fd: errReadFD, events: Int16(POLLIN), revents: 0))
            }

            if !pollFDs.isEmpty {
                let pollMs: Int32 = childReaped ? 15 : 25
                let prc = pollFDs.withUnsafeMutableBufferPointer { buf in
                    Darwin.poll(buf.baseAddress, nfds_t(buf.count), pollMs)
                }
                if prc > 0 {
                    pumpStdin()
                    drainFD(&outReadFD, into: &outData, truncatedFlag: &stdoutTruncated)
                    drainFD(&errReadFD, into: &errData, truncatedFlag: &dummyErrTruncated)
                }
            } else if !childReaped {
                Darwin.usleep(15_000)
            }

            if !childReaped {
                let waited = Darwin.waitpid(childPID, &waitStatus, WNOHANG)
                if waited == childPID {
                    childReaped = true
                    if inWriteFD >= 0 {
                        Darwin.close(inWriteFD)
                        inWriteFD = -1
                    }
                    postExitDrainDeadline = Date().addingTimeInterval(0.15)
                    drainFD(&outReadFD, into: &outData, truncatedFlag: &stdoutTruncated)
                    drainFD(&errReadFD, into: &errData, truncatedFlag: &dummyErrTruncated)
                } else if waited < 0 && errno != EINTR {
                    let waitErr = errno
                    let probe = Darwin.kill(childPID, 0)
                    if probe == 0 || errno == EPERM {
                        _ = Darwin.kill(-childPID, SIGKILL)
                        _ = Darwin.kill(childPID, SIGKILL)
                        reapBlocking(childPID, status: &waitStatus)
                    }
                    throw AgySwapError.keychainFailure(
                        status: Self.internalErrorStatus,
                        service: service,
                        account: account,
                        detail: "waitpid 失敗（errno \(waitErr)）"
                    )
                }
            }

            if childReaped {
                if timedOut {
                    break
                }
                if outReadFD < 0 && errReadFD < 0 {
                    break
                }
                if let drainLimit = postExitDrainDeadline, Date() >= drainLimit {
                    break
                }
            } else {
                let now = Date()
                if !sigtermSent && now >= deadline {
                    timedOut = true
                    sigtermSent = true
                    if inWriteFD >= 0 {
                        Darwin.close(inWriteFD)
                        inWriteFD = -1
                    }
                    _ = Darwin.kill(-childPID, SIGTERM)
                    _ = Darwin.kill(childPID, SIGTERM)
                    sigkillDeadline = now.addingTimeInterval(max(0.05, sigkillGraceSeconds))
                } else if sigtermSent, let killLimit = sigkillDeadline, now >= killLimit {
                    _ = Darwin.kill(-childPID, SIGKILL)
                    _ = Darwin.kill(childPID, SIGKILL)
                    reapBlocking(childPID, status: &waitStatus)
                    childReaped = true
                    break
                }
            }
        }

        let exitCode: Int32
        let termSignal: Int32?
        let low7 = waitStatus & 0x7f
        if low7 == 0 {
            exitCode = (waitStatus >> 8) & 0xff
            termSignal = nil
        } else if low7 != 0x7f {
            exitCode = 128 + low7
            termSignal = low7
        } else {
            exitCode = 1
            termSignal = nil
        }

        return ProcessResult(
            exitCode: exitCode,
            signal: termSignal,
            stdout: outData,
            stderr: errData,
            stdoutTruncated: stdoutTruncated,
            timedOut: timedOut
        )
    }

    private func reapBlocking(_ pid: pid_t, status: inout Int32) {
        while true {
            let reaped = Darwin.waitpid(pid, &status, 0)
            if reaped == pid {
                break
            }
            if reaped < 0 && errno == EINTR {
                continue
            }
            break
        }
    }
}

/// Test-mode KeychainStore that routes active-slot (`gemini/antigravity`) operations through `SecurityCLI`
/// while delegating all backup-slot (`agy-swap/<account>`) operations to an underlying `KeychainStore`
/// (e.g. `FileKeychainStore`). Supports `<test-dir>/inject.json` overrides for active-slot fault injection.
public final class SecurityCLIActiveKeychainStore: KeychainStore {
    private let securityCLI: SecurityCLI
    private let backupStore: KeychainStore
    private let injectProvider: () -> InjectConfig
    private let output: OutputSink

    public init(
        securityCLI: SecurityCLI,
        backupStore: KeychainStore,
        injectProvider: @escaping () -> InjectConfig = { InjectConfig() },
        output: OutputSink = StandardOutputSink()
    ) {
        self.securityCLI = securityCLI
        self.backupStore = backupStore
        self.injectProvider = injectProvider
        self.output = output
    }

    public func readActiveSlot() throws -> Data? {
        if injectProvider().liveReadFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.activeService,
                account: KeychainSlot.activeAccount,
                detail: "injected live_read_fail"
            )
        }
        return try securityCLI.readGenericPassword(
            service: KeychainSlot.activeService,
            account: KeychainSlot.activeAccount
        )
    }

    public func writeActiveSlot(_ data: Data) throws {
        if injectProvider().liveWriteFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.activeService,
                account: KeychainSlot.activeAccount,
                detail: "injected live_write_fail"
            )
        }
        try securityCLI.writeActiveSlot(data, output: output)
    }

    public func readActiveSlotForVerification() throws -> Data? {
        let actual = try readActiveSlot()
        if injectProvider().liveReadbackMismatch == true {
            return Data("injected-readback-mismatch".utf8)
        }
        return actual
    }

    public func readActiveSlotForRollbackVerification() throws -> Data? {
        let actual = try readActiveSlot()
        let inject = injectProvider()
        if inject.liveReadbackMismatch == true || inject.liveRollbackReadbackMismatch == true {
            return Data("injected-rollback-readback-mismatch".utf8)
        }
        return actual
    }

    public func writeActiveSlotRollback(_ data: Data) throws {
        if injectProvider().liveRollbackFail == true {
            throw AgySwapError.keychainFailure(
                status: -25293,
                service: KeychainSlot.activeService,
                account: KeychainSlot.activeAccount,
                detail: "injected live_rollback_fail"
            )
        }
        try securityCLI.writeActiveSlot(data, output: output)
    }

    public func readBackupSlot(account: String) throws -> Data? {
        try backupStore.readBackupSlot(account: account)
    }

    public func writeBackupSlot(account: String, data: Data) throws {
        try backupStore.writeBackupSlot(account: account, data: data)
    }

    public func listBackupAccounts() throws -> [String] {
        try backupStore.listBackupAccounts()
    }
}
