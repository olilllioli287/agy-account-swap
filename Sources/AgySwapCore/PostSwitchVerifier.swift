import Darwin
import Foundation

/// Shared executable path resolution for `run` and post-switch verification (spec 4.0 / 4.12).
/// Test builds only resolve explicit `--agy-bin` (or injected test path) and never contain
/// production `agy` binary paths.
public enum ExecutableResolver {
    public static func resolve(
        buildMode: BuildMode,
        configuredPath: String?,
        override: String?
    ) -> Result<String, AgySwapError> {
        let candidate: String?
        switch buildMode {
        case .production:
            candidate = configuredPath
        case .testing:
            candidate = override ?? configuredPath
        }

        guard let raw = candidate, !raw.isEmpty else {
            return .failure(.ioError("agy executable not found"))
        }

        if raw.contains("/") {
            let expanded = URL(fileURLWithPath: raw).path
            if FileManager.default.isExecutableFile(atPath: expanded) {
                return .success(expanded)
            }
            return .failure(.ioError("agy executable not found or not executable at \(expanded)"))
        }

        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") {
            let full = URL(fileURLWithPath: String(dir)).appendingPathComponent(raw).path
            if FileManager.default.isExecutableFile(atPath: full) {
                return .success(full)
            }
        }
        return .failure(.ioError("agy executable '\(raw)' not found in PATH"))
    }
}

/// Classification of a single `agy -p=/usage --print-timeout 60s` verification run (spec 4.12).
public enum PostSwitchVerificationOutcome: Equatable, Sendable {
    case passed
    case authFailed
    case indeterminate(reason: String)
}

/// Executes direct (non-`run`, non-registered) post-switch `agy -p=/usage --print-timeout 60s`
/// verification while the caller holds `lock` and `spawn.lock` exclusively (spec 4.12).
/// Captured output is strictly used for classification and never written to stdout/stderr/logs.
public enum PostSwitchVerifier {
    public static let defaultTimeoutSeconds: TimeInterval = 70.0
    public static let verifyArguments: [String] = ["-p=/usage", "--print-timeout", "60s"]
    private static let maxCapturedBytes = 512 * 1024

    public static func verifyOnce(
        buildMode: BuildMode,
        configuredPath: String?,
        overridePath: String?,
        timeout: TimeInterval = defaultTimeoutSeconds
    ) -> PostSwitchVerificationOutcome {
        let executablePath: String
        switch ExecutableResolver.resolve(
            buildMode: buildMode,
            configuredPath: configuredPath,
            override: overridePath
        ) {
        case .success(let path):
            executablePath = path
        case .failure:
            return .indeterminate(reason: "找不到 agy 執行檔")
        }

        return runAndClassify(executablePath: executablePath, timeout: timeout)
    }

    public static func classify(
        exitCode: Int32,
        stdout: String,
        stderr: String,
        timedOut: Bool
    ) -> PostSwitchVerificationOutcome {
        if timedOut {
            return .indeterminate(reason: "驗證逾時")
        }
        if exitCode == 0 {
            if hasUsageQuotaRow(stdout) {
                return .passed
            }
            return .indeterminate(reason: "未包含 /usage 額度列")
        }

        let combined = stripANSI(stdout + "\n" + stderr)
        if combined.range(of: "Authentication required", options: .caseInsensitive) != nil ||
           combined.range(of: "not logged into Antigravity", options: .caseInsensitive) != nil {
            return .authFailed
        }
        return .indeterminate(reason: "結束碼 \(exitCode)")
    }

    /// Returns true if `rawStdout` contains at least one `/usage` tab-separated quota row
    /// (`<pool>\t<item>\t<pct%>\t<reset>` or 3+ tab columns with a valid percentage in column 3).
    public static func hasUsageQuotaRow(_ rawStdout: String) -> Bool {
        let cleaned = stripANSI(rawStdout)
        for rawLine in cleaned.split(whereSeparator: \.isNewline) {
            var line = String(rawLine)
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let col0 = parts[0].trimmingCharacters(in: .whitespaces)
            let col1 = parts[1].trimmingCharacters(in: .whitespaces)
            let col2 = parts[2].trimmingCharacters(in: .whitespaces)
            if !col0.isEmpty && !col1.isEmpty && isPercentageToken(col2) {
                return true
            }
        }
        return false
    }

    private static func isPercentageToken(_ token: String) -> Bool {
        guard token.hasSuffix("%"), token.count >= 2 else { return false }
        let numberPart = token.dropLast()
        var sawDigit = false
        var sawDot = false
        for ch in numberPart {
            if ch >= "0" && ch <= "9" {
                sawDigit = true
            } else if ch == "." && !sawDot && sawDigit {
                sawDot = true
            } else {
                return false
            }
        }
        return sawDigit && !numberPart.hasSuffix(".")
    }

    private static func stripANSI(_ input: String) -> String {
        guard input.contains("\u{001B}") else { return input }
        guard let regex = try? NSRegularExpression(
            pattern: "\u{001B}(?:\\[[0-?]*[ -/]*[@-~]|[@-Z\\\\-_])",
            options: []
        ) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: "")
    }

    private static func runAndClassify(
        executablePath: String,
        timeout: TimeInterval
    ) -> PostSwitchVerificationOutcome {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&outPipe) == 0 else {
            return .indeterminate(reason: "建立 stdout pipe 失敗")
        }
        guard Darwin.pipe(&errPipe) == 0 else {
            Darwin.close(outPipe[0])
            Darwin.close(outPipe[1])
            return .indeterminate(reason: "建立 stderr pipe 失敗")
        }

        let devNull = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard devNull >= 0 else {
            for fd in outPipe + errPipe { Darwin.close(fd) }
            return .indeterminate(reason: "無法開啟 /dev/null")
        }

        for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1]] {
            _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        for readFD in [outPipe[0], errPipe[0]] {
            let flags = Darwin.fcntl(readFD, F_GETFL)
            if flags != -1 {
                _ = Darwin.fcntl(readFD, F_SETFL, flags | O_NONBLOCK)
            }
        }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            Darwin.close(devNull)
            for fd in outPipe + errPipe { Darwin.close(fd) }
            return .indeterminate(reason: "posix_spawn_file_actions_init 失敗")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        _ = posix_spawn_file_actions_adddup2(&fileActions, devNull, STDIN_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            Darwin.close(devNull)
            for fd in outPipe + errPipe { Darwin.close(fd) }
            return .indeterminate(reason: "posix_spawnattr_init 失敗")
        }
        defer { posix_spawnattr_destroy(&attr) }

        let spawnFlags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        _ = posix_spawnattr_setflags(&attr, spawnFlags)
        _ = posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executablePath] + verifyArguments
        var argvPtrs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argvPtrs.append(nil)
        defer {
            for ptr in argvPtrs {
                if let ptr { free(ptr) }
            }
        }

        let envStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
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

        Darwin.close(devNull)
        Darwin.close(outPipe[1])
        Darwin.close(errPipe[1])

        var outReadFD = outPipe[0]
        var errReadFD = errPipe[0]
        defer {
            if outReadFD >= 0 { Darwin.close(outReadFD) }
            if errReadFD >= 0 { Darwin.close(errReadFD) }
        }

        guard spawnRC == 0, childPID > 0 else {
            return .indeterminate(reason: "啟動驗證程序失敗")
        }

        var outData = Data()
        var errData = Data()
        var waitStatus: Int32 = 0
        var childReaped = false
        var timedOut = false
        var postExitDrainDeadline: Date?
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        var readBuffer = [UInt8](repeating: 0, count: 4096)

        func drainFD(_ fd: inout Int32, into storage: inout Data) {
            guard fd >= 0 else { return }
            while true {
                let n = Darwin.read(fd, &readBuffer, readBuffer.count)
                if n > 0 {
                    if storage.count < maxCapturedBytes {
                        let remaining = maxCapturedBytes - storage.count
                        storage.append(contentsOf: readBuffer[..<min(n, remaining)])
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

        while true {
            var pollFDs: [pollfd] = []
            if outReadFD >= 0 {
                pollFDs.append(pollfd(fd: outReadFD, events: Int16(POLLIN), revents: 0))
            }
            if errReadFD >= 0 {
                pollFDs.append(pollfd(fd: errReadFD, events: Int16(POLLIN), revents: 0))
            }

            if !pollFDs.isEmpty {
                let pollMs: Int32 = childReaped ? 20 : 50
                let prc = pollFDs.withUnsafeMutableBufferPointer { buf in
                    Darwin.poll(buf.baseAddress, nfds_t(buf.count), pollMs)
                }
                if prc > 0 {
                    drainFD(&outReadFD, into: &outData)
                    drainFD(&errReadFD, into: &errData)
                }
            } else if !childReaped {
                Darwin.usleep(20_000)
            }

            if !childReaped {
                let waited = Darwin.waitpid(childPID, &waitStatus, WNOHANG)
                if waited == childPID {
                    childReaped = true
                    postExitDrainDeadline = Date().addingTimeInterval(0.15)
                    drainFD(&outReadFD, into: &outData)
                    drainFD(&errReadFD, into: &errData)
                } else if waited < 0 && errno != EINTR {
                    let waitErr = errno
                    let probe = Darwin.kill(childPID, 0)
                    if probe == 0 || errno == EPERM {
                        _ = Darwin.kill(-childPID, SIGKILL)
                        _ = Darwin.kill(childPID, SIGKILL)
                        while true {
                            let reaped = Darwin.waitpid(childPID, &waitStatus, 0)
                            if reaped == childPID { break }
                            if reaped < 0 && errno == EINTR { continue }
                            break
                        }
                    }
                    return .indeterminate(reason: "waitpid 失敗（errno \(waitErr)）")
                }
            }

            if childReaped {
                if outReadFD < 0 && errReadFD < 0 {
                    break
                }
                if let drainLimit = postExitDrainDeadline, Date() >= drainLimit {
                    break
                }
            } else if Date() >= deadline {
                timedOut = true
                _ = Darwin.kill(-childPID, SIGKILL)
                _ = Darwin.kill(childPID, SIGKILL)
                while true {
                    let reaped = Darwin.waitpid(childPID, &waitStatus, 0)
                    if reaped == childPID { break }
                    if reaped < 0 && errno == EINTR { continue }
                    break
                }
                childReaped = true
                break
            }
        }

        let stdoutText = String(decoding: outData, as: UTF8.self)
        let stderrText = String(decoding: errData, as: UTF8.self)

        let exitCode: Int32
        let low7 = waitStatus & 0x7f
        if low7 == 0 {
            exitCode = (waitStatus >> 8) & 0xff
        } else if low7 != 0x7f {
            exitCode = 128 + low7
        } else {
            exitCode = 1
        }

        return classify(exitCode: exitCode, stdout: stdoutText, stderr: stderrText, timedOut: timedOut)
    }
}
