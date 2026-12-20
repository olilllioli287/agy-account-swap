import Darwin
import Foundation

// `struct flock` and `func flock(_:_:)` share the name `flock` in Darwin,
// so qualified `Darwin.flock` resolves to `struct flock` in Swift.
@_silgen_name("flock")
private func darwinFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Active `flock` guard. Releases lock and closes descriptor deterministically.
public final class LockHandle {
    private var fd: Int32
    private let clearOnRelease: Bool

    init(fd: Int32, clearOnRelease: Bool) {
        self.fd = fd
        self.clearOnRelease = clearOnRelease
    }

    deinit {
        release()
    }

    public func release() {
        guard fd >= 0 else { return }
        if clearOnRelease {
            _ = Darwin.lseek(fd, 0, SEEK_SET)
            _ = Darwin.ftruncate(fd, 0)
        }
        _ = darwinFlock(fd, LOCK_UN)
        _ = Darwin.close(fd)
        fd = -1
    }
}

/// Manages `<state>/lock` and `<state>/spawn.lock` via `flock`.
public final class LockManager {
    public static let defaultLockWaitSeconds: TimeInterval = 20 * 60

    private let stateStore: StateStore

    public init(stateStore: StateStore) {
        self.stateStore = stateStore
    }

    /// Acquires `<state>/lock` exclusively, waiting up to `timeout`.
    public func acquireStateLock(
        timeout: TimeInterval = LockManager.defaultLockWaitSeconds,
        signalCheck: (() -> Int32?)? = nil
    ) throws -> LockHandle {
        try stateStore.ensureStateDirectoryExists()
        let fd = try openLockFile(at: stateStore.lockFileURL)
        let deadline = Date().addingTimeInterval(timeout)

        while true {
            if let sig = signalCheck?() {
                Darwin.close(fd)
                throw AgySwapError.signalInterrupted(sig)
            }
            if darwinFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                writeHolderPID(to: fd)
                return LockHandle(fd: fd, clearOnRelease: true)
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err != EWOULDBLOCK && err != EAGAIN {
                Darwin.close(fd)
                throw AgySwapError.ioError("flock(lock) failed with errno \(err)")
            }
            if Date() >= deadline {
                let holder = readPIDFromDescriptor(fd)
                Darwin.close(fd)
                throw AgySwapError.lockTimeout(lockName: "lock", holderPID: holder)
            }
            Darwin.usleep(25_000)
        }
    }

    /// Attempts to acquire `<state>/lock` exclusively without blocking.
    /// Returns `nil` if another process currently holds the lock.
    public func tryAcquireStateLockNonBlocking() throws -> LockHandle? {
        guard FileManager.default.fileExists(atPath: stateStore.lockFileURL.path) else {
            // Even if lock file didn't exist yet, create/acquire when switching cleanup needs it.
            try stateStore.ensureStateDirectoryExists()
            let fd = try openLockFile(at: stateStore.lockFileURL)
            if darwinFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                writeHolderPID(to: fd)
                return LockHandle(fd: fd, clearOnRelease: true)
            }
            Darwin.close(fd)
            return nil
        }

        let fd = try openLockFile(at: stateStore.lockFileURL)
        if darwinFlock(fd, LOCK_EX | LOCK_NB) == 0 {
            writeHolderPID(to: fd)
            return LockHandle(fd: fd, clearOnRelease: true)
        }
        let err = errno
        Darwin.close(fd)
        if err == EWOULDBLOCK || err == EAGAIN || err == EINTR {
            return nil
        }
        throw AgySwapError.ioError("flock(lock) non-blocking failed with errno \(err)")
    }

    /// Acquires `<state>/spawn.lock` in shared mode for `run`, waiting up to `timeout`.
    /// Checks `signalCheck` on each polling cycle so signals abort immediately without registering.
    public func acquireSpawnShared(
        timeout: TimeInterval = LockManager.defaultLockWaitSeconds,
        signalCheck: () -> Int32?
    ) throws -> LockHandle {
        try stateStore.ensureStateDirectoryExists()
        let fd = try openLockFile(at: stateStore.spawnLockFileURL)
        let deadline = Date().addingTimeInterval(timeout)

        while true {
            if let sig = signalCheck() {
                Darwin.close(fd)
                throw AgySwapError.signalInterrupted(sig)
            }
            if darwinFlock(fd, LOCK_SH | LOCK_NB) == 0 {
                return LockHandle(fd: fd, clearOnRelease: false)
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err != EWOULDBLOCK && err != EAGAIN {
                Darwin.close(fd)
                throw AgySwapError.ioError("flock(spawn.lock SH) failed with errno \(err)")
            }
            if Date() >= deadline {
                Darwin.close(fd)
                let holder = bestEffortLockHolderPID()
                throw AgySwapError.lockTimeout(lockName: "spawn.lock", holderPID: holder)
            }
            Darwin.usleep(25_000)
        }
    }

    /// Acquires `<state>/spawn.lock` exclusively for `switch-for` / `use` step 3, up to `deadline`.
    /// Returns `nil` on timeout.
    public func acquireSpawnExclusive(until deadline: Date) throws -> LockHandle? {
        try stateStore.ensureStateDirectoryExists()
        let fd = try openLockFile(at: stateStore.spawnLockFileURL)

        while true {
            if darwinFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                return LockHandle(fd: fd, clearOnRelease: false)
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err != EWOULDBLOCK && err != EAGAIN {
                Darwin.close(fd)
                throw AgySwapError.ioError("flock(spawn.lock EX) failed with errno \(err)")
            }
            if Date() >= deadline {
                Darwin.close(fd)
                return nil
            }
            Darwin.usleep(25_000)
        }
    }

    private func openLockFile(at url: URL) throws -> Int32 {
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o644))
        if fd < 0 {
            throw AgySwapError.ioError("failed to open \(url.lastPathComponent) (errno \(errno))")
        }
        return fd
    }

    private func writeHolderPID(to fd: Int32) {
        let text = "\(getpid())\n"
        guard let data = text.data(using: .utf8) else { return }
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        _ = Darwin.ftruncate(fd, 0)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = Darwin.write(fd, base, raw.count)
            }
        }
    }

    private func readPIDFromDescriptor(_ fd: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = Darwin.pread(fd, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        let str = String(decoding: buffer[..<Int(count)], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return str.isEmpty ? nil : str
    }

    private func bestEffortLockHolderPID() -> String? {
        if let marker = stateStore.loadSwitching() {
            return String(marker.pid)
        }
        if let data = try? Data(contentsOf: stateStore.lockFileURL),
           let str = String(data: data, encoding: .utf8)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !str.isEmpty {
            return str
        }
        return nil
    }
}
