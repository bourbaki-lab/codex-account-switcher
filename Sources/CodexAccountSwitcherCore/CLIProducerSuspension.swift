import Darwin
import Foundation

/// The approval refers to this process birth and this directly invoked script only.
public struct CLIProducerDescriptor: Codable, Hashable, Sendable {
    public let identity: ProcessInstanceIdentity
    public let executable: String
    public let scriptPath: String

    public init(identity: ProcessInstanceIdentity, executable: String, scriptPath: String) {
        self.identity = identity
        self.executable = executable
        self.scriptPath = scriptPath
    }

    public var safeDescription: String {
        "\(URL(fileURLWithPath: scriptPath).lastPathComponent) (pid=\(identity.pid))"
    }

    static func detect(identity: ProcessInstanceIdentity, arguments: [String]) -> Self? {
        guard arguments.count >= 2 else { return nil }
        let executable = arguments[0]
        let script = arguments[1]
        // Keep the literal argv path: dedicated workers are often launched as
        // `python scripts/worker.py`. The watchdog revalidates this exact argv
        // and process birth before STOP/CONT; resolving against our cwd would
        // identify a different script. Options and parent traversal stay invalid.
        let scriptComponents = script.split(separator: "/", omittingEmptySubsequences: false)
        guard executable.hasPrefix("/"), !script.isEmpty, !script.hasPrefix("-"),
              !executable.contains(".app/"), !script.contains(".app/"),
              !scriptComponents.contains("..") else { return nil }
        let interpreter = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        let isPython = interpreter == "python" || interpreter == "python3"
            || (interpreter.hasPrefix("python3.") && interpreter.dropFirst(8).allSatisfy(\.isNumber))
        let ext = URL(fileURLWithPath: script).pathExtension.lowercased()
        guard (interpreter == "node" && ["js", "cjs", "mjs"].contains(ext))
                || (isPython && ext == "py") else { return nil }
        // A shared web server is not a dedicated CLI producer. Do not stop it.
        guard !["app.py", "server.py", "server.js", "server.cjs", "server.mjs"].contains(
            URL(fileURLWithPath: script).lastPathComponent.lowercased()
        ) else { return nil }
        return Self(identity: identity, executable: executable, scriptPath: script)
    }
}

public protocol CLIProducerSuspensionLease: AnyObject, Sendable {
    /// Fails if the watchdog expired/died or a producer resumed before the critical section ends.
    func validate() throws
    /// Idempotent. Waits for the independent watchdog to confirm resumption.
    func resume() throws
}

public protocol CLIProducerSuspending: Sendable {
    func suspend(approved: [CLIProducerDescriptor]) throws -> any CLIProducerSuspensionLease
}

struct CLIProducerProcessState: Equatable, Sendable {
    let identity: ProcessInstanceIdentity
    let parentPID: Int32
    let isStopped: Bool
    let arguments: [String]
}

protocol CLIProducerProcessControlling: Sendable {
    func state(for pid: Int32) -> CLIProducerProcessState?
    func stop(_ identity: ProcessInstanceIdentity) throws
    func resume(_ identity: ProcessInstanceIdentity) throws
}

struct DarwinCLIProducerController: CLIProducerProcessControlling {
    func state(for pid: Int32) -> CLIProducerProcessState? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid) else { return nil }
        let arguments = arguments(for: pid) ?? []
        let identity = ProcessInstanceIdentity(pid: pid, startSeconds: info.pbi_start_tvsec,
                                               startMicroseconds: info.pbi_start_tvusec)
        guard DarwinProcessIdentityReader().identity(for: pid) == identity else { return nil }
        return CLIProducerProcessState(identity: identity, parentPID: Int32(info.pbi_ppid),
                                       isStopped: info.pbi_status == 4, arguments: arguments)
    }

    func stop(_ identity: ProcessInstanceIdentity) throws { try signal(SIGSTOP, identity) }
    func resume(_ identity: ProcessInstanceIdentity) throws { try signal(SIGCONT, identity) }

    private func signal(_ signal: Int32, _ identity: ProcessInstanceIdentity) throws {
        guard DarwinProcessIdentityReader().identity(for: identity.pid) == identity else { return }
        guard Darwin.kill(identity.pid, signal) == 0 || errno == ESRCH else {
            throw SwitcherError.fileOperation("자동 작업 상태를 변경하지 못했습니다: pid=\(identity.pid)")
        }
    }

    private func arguments(for pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &bytes, &size, nil, 0) == 0 else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, count < 100_000 else { return nil }
        var index = MemoryLayout<Int32>.size
        // Kernel executable path, then NUL padding, then argv. Never read environment strings.
        while index < size && bytes[index] != 0 { index += 1 }
        while index < size && bytes[index] == 0 { index += 1 }
        var arguments: [String] = []
        for _ in 0..<count {
            let start = index
            while index < size && bytes[index] != 0 { index += 1 }
            guard index < size else { return nil }
            arguments.append(String(decoding: bytes[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }
}

/// All stop/resume ownership lives in the helper, so the GUI can crash or be restarted safely.
final class CLIProducerStopTransaction {
    private let controller: any CLIProducerProcessControlling
    private var stopped: [CLIProducerDescriptor] = []

    init(controller: any CLIProducerProcessControlling) { self.controller = controller }

    func begin(_ approved: [CLIProducerDescriptor], protectedPIDs: Set<Int32>) throws {
        do {
            for producer in approved {
                guard !protectedPIDs.contains(producer.identity.pid),
                      let state = controller.state(for: producer.identity.pid),
                      state.identity == producer.identity,
                      CLIProducerDescriptor.detect(identity: state.identity, arguments: state.arguments) == producer
                else { throw SwitcherError.fileOperation("자동 작업이 확인 당시와 달라 일시정지하지 않았습니다") }
                // A preexisting stopped job belongs to whoever stopped it; we must not resume it.
                if state.isStopped { continue }
                try controller.stop(producer.identity)
                stopped.append(producer)
                var stoppedState: CLIProducerProcessState?
                for _ in 0..<50 {
                    stoppedState = controller.state(for: producer.identity.pid)
                    if stoppedState?.identity != producer.identity || stoppedState?.isStopped == true { break }
                    usleep(2_000)
                }
                guard stoppedState?.identity == producer.identity, stoppedState?.isStopped == true else {
                    throw SwitcherError.fileOperation("자동 작업 일시정지를 확인하지 못했습니다")
                }
            }
        } catch {
            try? resume()
            throw error
        }
    }

    func validate(_ approved: [CLIProducerDescriptor]) throws {
        for producer in approved {
            guard let state = controller.state(for: producer.identity.pid),
                  state.identity == producer.identity, state.isStopped,
                  CLIProducerDescriptor.detect(identity: state.identity, arguments: state.arguments) == producer else {
                throw SwitcherError.fileOperation("자동 작업 일시정지가 해제되어 전환을 중단했습니다")
            }
        }
    }

    func resume() throws {
        var failed: [CLIProducerDescriptor] = []
        for producer in stopped.reversed() {
            let identity = producer.identity
            guard let state = controller.state(for: identity.pid), state.identity == identity else { continue }
            guard !state.arguments.isEmpty else { failed.append(producer); continue }
            // An externally resumed process may exec another job without changing its birth PID.
            guard CLIProducerDescriptor.detect(identity: identity, arguments: state.arguments) == producer else { continue }
            do {
                try controller.resume(identity)
                var resumed: CLIProducerProcessState?
                for _ in 0..<50 {
                    resumed = controller.state(for: identity.pid)
                    if resumed?.identity != identity || resumed?.isStopped == false { break }
                    usleep(2_000)
                }
                if resumed?.identity == identity && resumed?.isStopped == true { failed.append(producer) }
            } catch { failed.append(producer) }
        }
        stopped = failed
        guard failed.isEmpty else {
            throw SwitcherError.fileOperation("자동 작업 재개를 확인하지 못했습니다: " + failed.map { "pid=\($0.identity.pid)" }.joined(separator: ", "))
        }
    }
}

struct CLIProducerWatchdogConfiguration: Codable {
    let owner: ProcessInstanceIdentity
    let approved: [CLIProducerDescriptor]
    let maximumPause: TimeInterval
}

public struct CLIProducerSuspender: CLIProducerSuspending {
    private let executableURL: URL?
    private let maximumPause: TimeInterval

    public init(executableURL: URL? = Bundle.main.executableURL, maximumPause: TimeInterval = 120) {
        self.executableURL = executableURL
        self.maximumPause = maximumPause
    }

    public func suspend(approved: [CLIProducerDescriptor]) throws -> any CLIProducerSuspensionLease {
        guard !approved.isEmpty else { return EmptyCLIProducerLease() }
        guard let executableURL,
              let owner = DarwinProcessIdentityReader().identity(for: getpid()),
              maximumPause.isFinite, maximumPause > 0, maximumPause <= 300 else {
            throw SwitcherError.fileOperation("자동 작업 재개 감시 프로세스를 준비하지 못했습니다")
        }
        let config = CLIProducerWatchdogConfiguration(owner: owner, approved: Array(Set(approved)), maximumPause: maximumPause)
        let payload = try JSONEncoder().encode(config).base64EncodedString()
        let process = Process()
        let control = Pipe()
        let status = Pipe()
        process.executableURL = executableURL
        process.arguments = [CLIProducerWatchdog.argument, payload]
        process.standardInput = control
        process.standardOutput = status
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Only the helper owns the read end after spawn. EOF therefore tracks owner death.
        try? control.fileHandleForReading.close()
        try? status.fileHandleForWriting.close()
        let lease = WatchdogCLIProducerLease(process: process, control: control.fileHandleForWriting,
                                            status: status.fileHandleForReading, approved: config.approved)
        do {
            guard try lease.readStatus(timeout: 10) == "READY" else {
                throw SwitcherError.fileOperation("자동 작업 일시정지 또는 재개 감시 확인에 실패했습니다")
            }
            try lease.validate()
            return lease
        } catch {
            try? lease.resume()
            throw error
        }
    }
}

private final class EmptyCLIProducerLease: CLIProducerSuspensionLease, @unchecked Sendable {
    func validate() throws {}
    func resume() throws {}
}

private final class WatchdogCLIProducerLease: CLIProducerSuspensionLease, @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private let control: FileHandle
    private let status: FileHandle
    private let approved: [CLIProducerDescriptor]
    private var resumed = false
    private var statusBuffer = Data()

    init(process: Process, control: FileHandle, status: FileHandle, approved: [CLIProducerDescriptor]) {
        self.process = process; self.control = control; self.status = status; self.approved = approved
    }

    deinit { try? resume() }

    func validate() throws {
        try lock.withLock {
            guard !resumed, process.isRunning else {
                throw SwitcherError.fileOperation("자동 작업 일시정지 제한 시간이 지나 전환을 중단했습니다")
            }
            try CLIProducerStopTransaction(controller: DarwinCLIProducerController()).validate(approved)
        }
    }

    func resume() throws {
        try lock.withLock {
            if resumed { return }
            // EOF is the release command; no signal to the watchdog can interrupt its cleanup.
            try? control.close()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline { usleep(10_000) }
            guard !process.isRunning else {
                throw SwitcherError.fileOperation("자동 작업 재개 응답을 기다리는 중입니다")
            }
            // isRunning already established exit. waitUntilExit can wait forever on
            // Foundation's launch-thread run loop when called from a Swift task.
            guard process.terminationStatus == 0 else {
                throw SwitcherError.fileOperation("자동 작업 재개 감시 프로세스가 오류를 보고했습니다")
            }
            resumed = true
            try? status.close()
        }
    }

    func readStatus(timeout: TimeInterval) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let newline = statusBuffer.firstIndex(of: 10) {
                let line = String(decoding: statusBuffer[..<newline], as: UTF8.self)
                statusBuffer.removeSubrange(...newline)
                return line
            }
            var item = pollfd(fd: status.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let result = Darwin.poll(&item, 1, 100)
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { break }
            if result > 0 {
                var bytes = [UInt8](repeating: 0, count: 256)
                let count = Darwin.read(status.fileDescriptor, &bytes, bytes.count)
                guard count > 0 else { break }
                statusBuffer.append(contentsOf: bytes.prefix(count))
            }
        }
        throw SwitcherError.fileOperation("자동 작업 일시정지 확인 응답이 없습니다")
    }
}

public enum CLIProducerWatchdog {
    public static let argument = "--cli-producer-watchdog"

    /// Dispatch before NSApplication/SwiftUI initialization. nil means normal app startup.
    public static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Int32? {
        guard arguments.dropFirst().first == argument else { return nil }
        guard arguments.count == 3, let bytes = Data(base64Encoded: arguments[2]),
              let config = try? JSONDecoder().decode(CLIProducerWatchdogConfiguration.self, from: bytes),
              config.owner.pid == getppid(), config.maximumPause.isFinite,
              config.maximumPause > 0, config.maximumPause <= 300,
              !config.approved.isEmpty, config.approved.count <= 32 else { return 64 }
        return run(config, controlFD: STDIN_FILENO, statusFD: STDOUT_FILENO)
    }

    static func run(_ config: CLIProducerWatchdogConfiguration, controlFD: Int32, statusFD: Int32) -> Int32 {
        // Detach from the app's process group. A GUI crash or relaunch must not kill cleanup.
        _ = setsid()
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        let controller = DarwinCLIProducerController()
        let identityReader = DarwinProcessIdentityReader()
        let transaction = CLIProducerStopTransaction(controller: controller)
        var protectedPIDs: Set<Int32> = [getpid()]
        var ancestor = config.owner.pid
        while ancestor > 1, protectedPIDs.insert(ancestor).inserted {
            guard let state = controller.state(for: ancestor) else { break }
            ancestor = state.parentPID
        }
        guard identityReader.identity(for: config.owner.pid) == config.owner else { return 65 }
        var operationFailed = false
        do {
            try transaction.begin(config.approved, protectedPIDs: protectedPIDs)
            writeLine("READY", to: statusFD)
            let deadline = ContinuousClock.now.advanced(by: .seconds(config.maximumPause))
            while ContinuousClock.now < deadline,
                  identityReader.identity(for: config.owner.pid) == config.owner {
                var item = pollfd(fd: controlFD, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
                let result = Darwin.poll(&item, 1, 100)
                if result > 0 { break } // EOF, release, or pipe failure all resume the producer.
                if result < 0 && errno != EINTR { break }
            }
        } catch {
            writeLine("ERROR", to: statusFD)
            operationFailed = true
        }
        // Retry a transient SIGCONT failure without dropping ownership of the stopped process.
        for _ in 0..<20 {
            do {
                try transaction.resume()
                writeLine("RESUMED", to: statusFD)
                return operationFailed ? 66 : 0
            } catch { usleep(100_000) }
        }
        writeLine("RESUME_FAILED", to: statusFD)
        return 67
    }

    private static func writeLine(_ text: String, to fd: Int32) {
        let data = Array((text + "\n").utf8)
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
}
