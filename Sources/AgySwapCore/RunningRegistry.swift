import Darwin
import Foundation

/// Manages `<state>/running/<pid>` without acquiring `<state>/lock`.
public final class RunningRegistry {
    private let stateStore: StateStore

    public init(stateStore: StateStore) {
        self.stateStore = stateStore
    }

    public func register(pid: Int32, at now: Date) throws {
        guard pid > 0 else {
            throw AgySwapError.invalidArguments("pid must be a positive integer")
        }
        try FileManager.default.createDirectory(
            at: stateStore.runningDirectoryURL,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let record = RunningRecord(
            pid: pid,
            registeredAt: ISODateCoding.formatPrecise(now),
            registeredAtEpoch: now.timeIntervalSince1970
        )
        let data = try JSONEncoder().encode(record)
        let destination = stateStore.runningDirectoryURL.appendingPathComponent("\(pid)")
        try StateStore.writeAtomically(data: data, to: destination)
    }

    public func unregister(pid: Int32) throws {
        guard pid > 0 else {
            throw AgySwapError.invalidArguments("pid must be a positive integer")
        }
        let destination = stateStore.runningDirectoryURL.appendingPathComponent("\(pid)")
        try StateStore.unlinkIfExists(destination.path)
    }

    /// Scans `<state>/running/`, removes dead or PID-reused entries, and returns live registered PIDs.
    public func pruneAndListActivePIDs(inspector: ProcessInspector) -> Set<Int32> {
        let dir = stateStore.runningDirectoryURL
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }

        var livePIDs: Set<Int32> = []
        let decoder = JSONDecoder()

        for fileURL in entries {
            let name = fileURL.lastPathComponent
            if name.hasPrefix(".") { continue }
            guard let pid = Int32(name), pid > 0 else { continue }

            let registeredAtEpoch: Double
            if let data = try? Data(contentsOf: fileURL),
               let record = try? decoder.decode(RunningRecord.self, from: data) {
                registeredAtEpoch = record.registeredAtEpoch
            } else if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                      let mdate = attrs[.modificationDate] as? Date {
                registeredAtEpoch = mdate.timeIntervalSince1970
            } else {
                _ = Darwin.unlink(fileURL.path)
                continue
            }

            if isProcessStillSameInstance(pid: pid, registeredAtEpoch: registeredAtEpoch, inspector: inspector) {
                livePIDs.insert(pid)
            } else {
                _ = Darwin.unlink(fileURL.path)
            }
        }

        return livePIDs
    }

    private func isProcessStillSameInstance(
        pid: Int32,
        registeredAtEpoch: Double,
        inspector: ProcessInspector
    ) -> Bool {
        if let startTime = inspector.startTime(forPID: pid) {
            // If observed process started strictly after registration, the PID was reused.
            if startTime.timeIntervalSince1970 > registeredAtEpoch + 0.000001 {
                return false
            }
            return true
        }

        // Not present in inspected process list; verify with kill(pid, 0) (handles real child processes in test mode).
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }
}
