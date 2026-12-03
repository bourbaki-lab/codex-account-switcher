import Darwin
import Foundation

/// Kernel birth time distinguishes a process instance from a later reuse of its PID.
public struct ProcessInstanceIdentity: Codable, Equatable, Hashable, Sendable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }
}

public protocol ProcessIdentityReading: Sendable {
    func identity(for pid: Int32) -> ProcessInstanceIdentity?
}

public struct DarwinProcessIdentityReader: ProcessIdentityReading {
    public init() {}

    public func identity(for pid: Int32) -> ProcessInstanceIdentity? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let actualSize = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard actualSize == expectedSize, info.pbi_pid == UInt32(pid) else { return nil }
        return ProcessInstanceIdentity(
            pid: pid,
            startSeconds: info.pbi_start_tvsec,
            startMicroseconds: info.pbi_start_tvusec
        )
    }

    func snapshot() -> [Int32: ProcessInstanceIdentity] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [:] }
        var pids = [Int32](repeating: 0, count: Int(estimate) + 256)
        let byteCount = Int32(pids.count * MemoryLayout<Int32>.stride)
        let count = proc_listallpids(&pids, byteCount)
        guard count > 0 else { return [:] }
        return Dictionary(uniqueKeysWithValues: pids.prefix(min(Int(count), pids.count)).compactMap { pid in
            identity(for: pid).map { (pid, $0) }
        })
    }
}
