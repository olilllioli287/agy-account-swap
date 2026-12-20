import Darwin
import Foundation
import AgySwapCore

#if !AGY_SWAP_TEST
/// Production process inspector using macOS `libproc`.
final class SystemProcessInspector: ProcessInspector {
    private let knownAgyPaths: Set<String>

    static func candidateAgyPaths(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        [
            homeDirectory.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]
    }

    static func findFirstExistingAgyPath(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        for candidate in candidateAgyPaths(homeDirectory: homeDirectory) {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return resolveRealPath(candidate) ?? candidate
            }
        }
        return nil
    }

    static func resolveRealPath(_ path: String) -> String? {
        guard let resolvedPtr = Darwin.realpath(path, nil) else {
            return nil
        }
        defer { Darwin.free(resolvedPtr) }
        return String(cString: resolvedPtr)
    }

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        var resolvedSet: Set<String> = []
        for candidate in Self.candidateAgyPaths(homeDirectory: homeDirectory) {
            resolvedSet.insert(candidate)
            if let real = Self.resolveRealPath(candidate) {
                resolvedSet.insert(real)
            }
        }
        self.knownAgyPaths = resolvedSet
    }

    func listProcesses() -> [ObservedProcess] {
        let estimatedBytes = Darwin.proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard estimatedBytes > 0 else {
            return []
        }

        let capacity = (Int(estimatedBytes) / MemoryLayout<pid_t>.stride) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBytes { rawBuffer in
            Darwin.proc_listpids(UInt32(PROC_ALL_PIDS), 0, rawBuffer.baseAddress, Int32(rawBuffer.count))
        }
        guard actualBytes > 0 else {
            return []
        }

        let count = Int(actualBytes) / MemoryLayout<pid_t>.stride
        var observed: [ObservedProcess] = []
        observed.reserveCapacity(count)

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            guard let start = startTime(forPID: pid) else { continue }

            let path = executablePath(forPID: pid) ?? ""
            let kind: ObservedProcess.Kind
            if !path.isEmpty && AntigravityAppMatcher.isAntigravityApp(path: path) {
                kind = .app
            } else if !path.isEmpty && knownAgyPaths.contains(path) {
                kind = .agy
            } else {
                kind = .other
            }

            observed.append(ObservedProcess(pid: pid, path: path, startTime: start, kind: kind))
        }

        return observed
    }

    func startTime(forPID pid: Int32) -> Date? {
        var bsdInfo = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bytesRead = withUnsafeMutablePointer(to: &bsdInfo) { ptr in
            Darwin.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ptr, expectedSize)
        }
        guard bytesRead == expectedSize else {
            return nil
        }
        let seconds = Double(bsdInfo.pbi_start_tvsec) + (Double(bsdInfo.pbi_start_tvusec) / 1_000_000.0)
        return Date(timeIntervalSince1970: seconds)
    }

    private func executablePath(forPID pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let len = buffer.withUnsafeMutableBufferPointer { ptr in
            Darwin.proc_pidpath(pid, ptr.baseAddress, UInt32(ptr.count))
        }
        guard len > 0 else { return nil }
        return String(cString: buffer)
    }
}
#endif
