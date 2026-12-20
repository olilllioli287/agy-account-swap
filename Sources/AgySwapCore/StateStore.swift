import Darwin
import Foundation

/// Manages persistent files inside `<state>` (`state.json`, `journal.json`, `switching`, `swap.log`).
public final class StateStore {
    public let stateDirectory: URL

    public var stateFileURL: URL { stateDirectory.appendingPathComponent("state.json") }
    /// 換帳號的優先順序（12/13 使用者要調整順位）：一行一個帳號名，# 開頭為註解；沒列到的照原本字母順序排在後面。
    public var priorityFileURL: URL { stateDirectory.appendingPathComponent("priority.txt") }

    public func loadPriority() -> [String] {
        guard let text = try? String(contentsOf: priorityFileURL, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
    public var generationFileURL: URL { stateDirectory.appendingPathComponent("generation") }
    public var journalFileURL: URL { stateDirectory.appendingPathComponent("journal.json") }
    public var switchingFileURL: URL { stateDirectory.appendingPathComponent("switching") }
    public var swapLogURL: URL { stateDirectory.appendingPathComponent("swap.log") }
    public var lockFileURL: URL { stateDirectory.appendingPathComponent("lock") }
    public var spawnLockFileURL: URL { stateDirectory.appendingPathComponent("spawn.lock") }
    public var runningDirectoryURL: URL { stateDirectory.appendingPathComponent("running", isDirectory: true) }

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
    }

    public func ensureStateDirectoryExists() throws {
        try FileManager.default.createDirectory(
            at: stateDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
    }

    public func loadState() throws -> SwapStateData {
        guard FileManager.default.fileExists(atPath: stateFileURL.path) else {
            if let genText = try? String(contentsOf: generationFileURL, encoding: .utf8),
               let genVal = Int(genText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return SwapStateData(gen: genVal)
            }
            return SwapStateData()
        }
        let data = try Data(contentsOf: stateFileURL)
        return try JSONDecoder().decode(SwapStateData.self, from: data)
    }

    public func saveState(_ state: SwapStateData) throws {
        try ensureStateDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try Self.writeAtomically(data: data, to: stateFileURL)
        if let genData = "\(state.gen)\n".data(using: .utf8) {
            try Self.writeAtomically(data: genData, to: generationFileURL)
        }
    }

    /// Returns a copy of `state` with expired `exhausted` timestamps (`until <= now`) removed.
    public func prunedState(_ state: SwapStateData, now: Date) -> SwapStateData {
        var copy = state
        var cleaned: [String: [String: String]] = [:]
        for (account, pools) in state.exhausted {
            var activePools: [String: String] = [:]
            for (pool, iso) in pools {
                if let until = ISODateCoding.parse(iso), until > now {
                    activePools[pool] = iso
                }
            }
            if !activePools.isEmpty {
                cleaned[account] = activePools
            }
        }
        copy.exhausted = cleaned
        return copy
    }

    public func journalExists() -> Bool {
        FileManager.default.fileExists(atPath: journalFileURL.path)
    }

    public func loadJournal() throws -> JournalEntry? {
        guard FileManager.default.fileExists(atPath: journalFileURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: journalFileURL)
        return try JSONDecoder().decode(JournalEntry.self, from: data)
    }

    public func saveJournal(_ entry: JournalEntry) throws {
        try ensureStateDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entry)
        try Self.writeAtomically(data: data, to: journalFileURL)
    }

    public func deleteJournal() throws {
        try Self.unlinkIfExists(journalFileURL.path)
    }

    public func switchingExists() -> Bool {
        FileManager.default.fileExists(atPath: switchingFileURL.path)
    }

    public func loadSwitching() -> SwitchingMarker? {
        guard let data = try? Data(contentsOf: switchingFileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(SwitchingMarker.self, from: data)
    }

    public func saveSwitching(_ marker: SwitchingMarker) throws {
        try ensureStateDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(marker)
        try Self.writeAtomically(data: data, to: switchingFileURL)
    }

    public func deleteSwitching() throws {
        try Self.unlinkIfExists(switchingFileURL.path)
    }

    public func appendSwapLog(
        timestamp: Date,
        command: String,
        from: String?,
        to: String?,
        pool: String?,
        exitCode: Int32,
        reason: String,
        extraFields: [String] = []
    ) throws {
        try ensureStateDirectoryExists()
        var fields = [
            ISODateCoding.format(timestamp),
            sanitizeLogField(command),
            sanitizeLogField(from ?? "-"),
            sanitizeLogField(to ?? "-"),
            sanitizeLogField(pool ?? "-"),
            String(exitCode),
            sanitizeLogField(reason)
        ]
        fields.append(contentsOf: extraFields.map { sanitizeLogField($0) })
        let line = fields.joined(separator: "\t") + "\n"

        guard let data = line.data(using: .utf8) else { return }
        let fd = Darwin.open(swapLogURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, mode_t(0o644))
        guard fd >= 0 else {
            throw AgySwapError.ioError("failed to open swap.log (errno \(errno))")
        }
        defer { Darwin.close(fd) }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AgySwapError.ioError("failed to write swap.log (errno \(errno))")
                }
                written += n
            }
        }
    }

    private func sanitizeLogField(_ value: String) -> String {
        value.replacingOccurrences(of: "\t", with: " ")
             .replacingOccurrences(of: "\n", with: " ")
             .replacingOccurrences(of: "\r", with: " ")
    }

    public static func writeAtomically(data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tmp, options: [])
            if Darwin.rename(tmp.path, destination.path) != 0 {
                let err = errno
                _ = Darwin.unlink(tmp.path)
                throw AgySwapError.ioError("rename failed for \(destination.lastPathComponent) (errno \(err))")
            }
        } catch {
            _ = Darwin.unlink(tmp.path)
            throw error
        }
    }

    public static func unlinkIfExists(_ path: String) throws {
        if Darwin.unlink(path) != 0 && errno != ENOENT {
            throw AgySwapError.ioError("unlink failed for \(path) (errno \(errno))")
        }
    }
}
