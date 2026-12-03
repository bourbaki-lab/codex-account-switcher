import Darwin
import Foundation

public protocol CodexProcessScanning: Sendable {
    func scan(officialAppPath: String?) throws -> [ProcessSummary]
}

extension CodexProcessScanner: CodexProcessScanning {}

public enum ProcessTerminationSignal: Equatable, Sendable {
    case interrupt
    case terminate
    case forceKill

    fileprivate var rawValue: Int32 {
        switch self {
        case .interrupt: SIGINT
        case .terminate: SIGTERM
        case .forceKill: SIGKILL
        }
    }
}

public protocol ProcessSignaling: Sendable {
    func send(_ signal: ProcessTerminationSignal, to pid: Int32) throws
}

public struct DarwinProcessSignalSender: ProcessSignaling {
    public init() {}

    public func send(_ signal: ProcessTerminationSignal, to pid: Int32) throws {
        guard pid > 1 else {
            throw SwitcherError.fileOperation("안전하지 않은 프로세스 ID는 종료할 수 없습니다: \(pid)")
        }
        guard Darwin.kill(pid, signal.rawValue) == 0 else {
            if errno == ESRCH { return }
            throw SwitcherError.fileOperation("Codex CLI 프로세스에 종료 신호를 보내지 못했습니다: pid=\(pid)")
        }
    }
}

public struct CodexProcessController: Sendable {
    private let scanner: any CodexProcessScanning
    private let signalSender: any ProcessSignaling
    private let identityReader: any ProcessIdentityReading

    public init(
        scanner: any CodexProcessScanning = CodexProcessScanner(),
        signalSender: any ProcessSignaling = DarwinProcessSignalSender(),
        identityReader: any ProcessIdentityReading = DarwinProcessIdentityReader()
    ) {
        self.scanner = scanner
        self.signalSender = signalSender
        self.identityReader = identityReader
    }

    public func closeConflictingProcesses(
        officialAppPath: String?,
        forceKillApproved: Bool = false,
        interruptGracePeriod: Duration = .seconds(1),
        terminationTimeout: Duration = .seconds(5),
        forceKillTimeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(250)
    ) async throws {
        var blockers = try currentBlockers(officialAppPath: officialAppPath)
        guard !blockers.isEmpty else { return }
        let approved = try approvedInstances(in: blockers)

        try send(.interrupt, to: blockers.compactMap(\.instanceIdentity), approved: approved)
        if interruptGracePeriod > .zero {
            try await Task.sleep(for: interruptGracePeriod)
        }

        blockers = try currentBlockers(officialAppPath: officialAppPath)
        try validate(blockers, approved: approved)
        guard !blockers.isEmpty else { return }
        // Signal the originally captured native children too, even if a wrapper
        // has exited and their parent PID has changed to launchd.
        try send(.terminate, to: Array(approved.values), approved: approved)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: terminationTimeout)
        while true {
            blockers = try currentBlockers(officialAppPath: officialAppPath)
            try validate(blockers, approved: approved)
            if blockers.isEmpty { return }
            guard clock.now < deadline else { break }
            if pollInterval > .zero {
                try await Task.sleep(for: pollInterval)
            }
        }
        guard forceKillApproved else {
            throw SwitcherError.activeProcessTerminationFailed(blockers.map(\.safeDescription))
        }
        try Task.checkCancellation()
        try send(.forceKill, to: Array(approved.values), approved: approved)
        let forceDeadline = clock.now.advanced(by: forceKillTimeout)
        while true {
            blockers = try currentBlockers(officialAppPath: officialAppPath)
            try validate(blockers, approved: approved)
            if blockers.isEmpty { return }
            guard clock.now < forceDeadline else {
                throw SwitcherError.activeProcessTerminationFailed(blockers.map(\.safeDescription))
            }
            if pollInterval > .zero {
                try await Task.sleep(for: pollInterval)
            }
        }
    }

    private func currentBlockers(officialAppPath: String?) throws -> [ProcessSummary] {
        try scanner.scan(officialAppPath: officialAppPath).filter(\.blocksSwitch)
    }

    private func approvedInstances(in blockers: [ProcessSummary]) throws -> [Int32: ProcessInstanceIdentity] {
        var approved: [Int32: ProcessInstanceIdentity] = [:]
        for blocker in blockers {
            guard let root = blocker.instanceIdentity else {
                throw SwitcherError.activeProcessTerminationFailed([blocker.safeDescription + " (프로세스 시작 정보 확인 필요)"])
            }
            for instance in [root] + blocker.terminationTargets {
                approved[instance.pid] = instance
            }
        }
        return approved
    }

    private func validate(
        _ blockers: [ProcessSummary],
        approved: [Int32: ProcessInstanceIdentity]
    ) throws {
        let changed = blockers.filter { blocker in
            guard let root = blocker.instanceIdentity, approved[root.pid] == root else { return true }
            return blocker.terminationTargets.contains { approved[$0.pid] != $0 }
        }
        guard changed.isEmpty else {
            // A producer may start a different task after its previous child exits.
            // Approval for the old CLI tree does not authorize killing that new job.
            throw SwitcherError.activeProcessTerminationFailed(changed.map { $0.safeDescription + " (새로 실행된 CLI)" })
        }
    }

    private func send(
        _ signal: ProcessTerminationSignal,
        to instances: [ProcessInstanceIdentity],
        approved: [Int32: ProcessInstanceIdentity]
    ) throws {
        for instance in instances.sorted(by: { $0.pid < $1.pid }) {
            guard approved[instance.pid] == instance,
                  identityReader.identity(for: instance.pid) == instance else { continue }
            try signalSender.send(signal, to: instance.pid)
        }
    }
}
