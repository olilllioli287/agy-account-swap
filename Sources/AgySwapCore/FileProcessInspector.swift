import Darwin
import Foundation

/// Shared matcher for `/Applications/Antigravity*.app/` executable paths (including Helper apps).
public enum AntigravityAppMatcher {
    public static func isAntigravityApp(path: String) -> Bool {
        let prefix = "/Applications/Antigravity"
        guard path.hasPrefix(prefix) else { return false }
        let afterApps = path.dropFirst("/Applications/".count)
        guard let slashIdx = afterApps.firstIndex(of: "/") else {
            return false
        }
        let bundleName = afterApps[..<slashIdx]
        return bundleName.hasPrefix("Antigravity") && bundleName.hasSuffix(".app")
    }
}

/// File-backed `ProcessInspector` for test mode (`<test-dir>/procs`).
/// Intentionally contains none of the production `agy` binary paths;
/// only `--agy-bin` (plus Antigravity App bundles) counts as agy/App in test mode.
public final class FileProcessInspector: ProcessInspector {
    public let procsFileURL: URL
    public let agyBinaryPath: String?
    private let matchedAgyPaths: Set<String>

    public init(testDirectory: URL, agyBinaryPath: String? = nil) {
        self.procsFileURL = testDirectory.appendingPathComponent("procs", isDirectory: false)
        self.agyBinaryPath = agyBinaryPath
        self.matchedAgyPaths = Self.normalizedPathVariants(for: agyBinaryPath)
    }

    public func listProcesses() -> [ObservedProcess] {
        guard let data = try? Data(contentsOf: procsFileURL),
              let rawText = String(data: data, encoding: .utf8) else {
            return []
        }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if trimmed.hasPrefix("[") {
            if let entries = try? JSONDecoder().decode([RawJSONProc].self, from: data) {
                return entries.map { $0.toObserved(matchedAgyPaths: matchedAgyPaths) }
            }
            return []
        }

        if trimmed.hasPrefix("{") {
            if let wrapper = try? JSONDecoder().decode(RawJSONWrapper.self, from: data) {
                return wrapper.processes.map { $0.toObserved(matchedAgyPaths: matchedAgyPaths) }
            }
            return []
        }

        return parseLineBased(trimmed)
    }

    public func startTime(forPID pid: Int32) -> Date? {
        listProcesses().first(where: { $0.pid == pid })?.startTime
    }

    private func parseLineBased(_ text: String) -> [ObservedProcess] {
        var result: [ObservedProcess] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            let parts: [String]
            if line.contains("\t") {
                parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            } else {
                parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            }

            guard parts.count >= 2, let pid = Int32(parts[0]), pid > 0 else { continue }
            let path = parts[1]
            let startTime: Date
            if parts.count >= 3, let parsed = Self.parseDateOrEpoch(parts[2]) {
                startTime = parsed
            } else {
                startTime = .distantPast
            }

            let kind = Self.classifyTestPath(path, matchedAgyPaths: matchedAgyPaths)
            result.append(ObservedProcess(pid: pid, path: path, startTime: startTime, kind: kind))
        }
        return result
    }

    public static func classifyTestPath(_ path: String, agyBinaryPath: String? = nil) -> ObservedProcess.Kind {
        classifyTestPath(path, matchedAgyPaths: normalizedPathVariants(for: agyBinaryPath))
    }

    private static func classifyTestPath(_ path: String, matchedAgyPaths: Set<String>) -> ObservedProcess.Kind {
        if AntigravityAppMatcher.isAntigravityApp(path: path) {
            return .app
        }
        if !matchedAgyPaths.isEmpty {
            let candidates = normalizedPathVariants(for: path)
            if !matchedAgyPaths.isDisjoint(with: candidates) {
                return .agy
            }
        }
        return .other
    }

    public static func normalizedPathVariants(for path: String?) -> Set<String> {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return []
        }
        var variants: Set<String> = [raw]
        if raw.contains("/") {
            let url = URL(fileURLWithPath: raw)
            variants.insert(url.standardized.path)
            variants.insert(url.resolvingSymlinksInPath().path)
            if let resolvedPtr = Darwin.realpath(raw, nil) {
                variants.insert(String(cString: resolvedPtr))
                Darwin.free(resolvedPtr)
            }
            for candidate in Array(variants) {
                if candidate.hasPrefix("/tmp/") {
                    variants.insert("/private" + candidate)
                } else if candidate.hasPrefix("/private/tmp/") {
                    variants.insert(String(candidate.dropFirst("/private".count)))
                } else if candidate.hasPrefix("/var/") {
                    variants.insert("/private" + candidate)
                } else if candidate.hasPrefix("/private/var/") {
                    variants.insert(String(candidate.dropFirst("/private".count)))
                }
            }
        }
        return variants
    }

    private static func parseDateOrEpoch(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let iso = ISODateCoding.parse(trimmed) {
            return iso
        }
        if let epoch = Double(trimmed), epoch.isFinite {
            return Date(timeIntervalSince1970: epoch)
        }
        return nil
    }

    private struct RawJSONWrapper: Decodable {
        var processes: [RawJSONProc]
    }

    private enum FlexTimestamp: Decodable {
        case string(String)
        case number(Double)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let num = try? container.decode(Double.self) {
                self = .number(num)
            } else {
                let str = try container.decode(String.self)
                self = .string(str)
            }
        }

        var date: Date? {
            switch self {
            case .string(let s):
                return FileProcessInspector.parseDateOrEpoch(s)
            case .number(let n):
                return n.isFinite ? Date(timeIntervalSince1970: n) : nil
            }
        }
    }

    private struct RawJSONProc: Decodable {
        var pid: Int32
        var path: String
        var start_time: FlexTimestamp?
        var startTime: FlexTimestamp?
        var kind: ObservedProcess.Kind?

        func toObserved(matchedAgyPaths: Set<String>) -> ObservedProcess {
            let date = start_time?.date ?? startTime?.date ?? .distantPast
            let resolvedKind = kind ?? FileProcessInspector.classifyTestPath(path, matchedAgyPaths: matchedAgyPaths)
            return ObservedProcess(pid: pid, path: path, startTime: date, kind: resolvedKind)
        }
    }
}
