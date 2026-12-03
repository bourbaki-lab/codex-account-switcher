import Darwin
import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

final class ProcessForceTerminationTests: XCTestCase {
    func testScannerCapturesWrapperAndNativeButNeverProducer() throws {
        let identities = Dictionary(uniqueKeysWithValues: [200, 300, 301, 400].map { (Int32($0), instance(Int32($0))) })
        let sample = """
        200 1 /opt/homebrew/bin/node /Users/test/scripts/batch-worker.cjs
        300 200 node /opt/homebrew/bin/codex exec
        301 300 /opt/homebrew/lib/node_modules/@openai/codex/vendor/bin/codex exec
        400 301 /bin/sleep 20
        """
        let results = CodexProcessScanner().parse(output: sample, officialAppPath: nil, identities: identities)
        XCTAssertEqual(results.map(\.pid), [300])
        XCTAssertEqual(results.first?.instanceIdentity, instance(300))
        XCTAssertEqual(results.first?.terminationTargets, [instance(300), instance(301)])
    }

    func testScannerDoesNotAuthorizeTreeWithUnverifiedNativeChild() {
        let sample = """
        300 200 node /opt/homebrew/bin/codex exec
        301 300 /opt/homebrew/bin/codex exec
        """
        let results = CodexProcessScanner().parse(output: sample, officialAppPath: nil, identities: [300: instance(300)])
        XCTAssertNil(results.first?.instanceIdentity)
    }

    func testForceKillRequiresOptInAndKillsBothCapturedCLIInstances() async throws {
        let state = ForceControlState(initial: tree())
        try await controller(state).closeConflictingProcesses(
            officialAppPath: nil,
            forceKillApproved: true,
            interruptGracePeriod: .zero,
            terminationTimeout: .zero,
            forceKillTimeout: .zero,
            pollInterval: .zero
        )
        XCTAssertEqual(state.signals(), [
            .init(.interrupt, 300), .init(.terminate, 300), .init(.terminate, 301),
            .init(.forceKill, 300), .init(.forceKill, 301)
        ])
        XCTAssertTrue(state.scan().isEmpty)
    }

    func testDefaultNeverForceKills() async {
        let state = ForceControlState(initial: tree())
        do {
            try await controller(state).closeConflictingProcesses(
                officialAppPath: nil, interruptGracePeriod: .zero, terminationTimeout: .zero, pollInterval: .zero
            )
            XCTFail("Refused termination must not look successful")
        } catch {}
        XCTAssertFalse(state.signals().contains { $0.signal == .forceKill })
    }

    func testRespawnedCLIIsNotKilledEvenWithForceApproval() async {
        let replacement = ProcessSummary(
            pid: 302, parentPID: 200, executable: "/tmp/codex", isOfficialAppProcess: false,
            blocksSwitch: true, instanceIdentity: instance(302), terminationTargets: [instance(302)]
        )
        let state = ForceControlState(initial: tree(), respawnAfterTermination: replacement)
        do {
            try await controller(state).closeConflictingProcesses(
                officialAppPath: nil, forceKillApproved: true,
                interruptGracePeriod: .zero, terminationTimeout: .zero, forceKillTimeout: .zero, pollInterval: .zero
            )
            XCTFail("A different CLI task must require a new decision")
        } catch SwitcherError.activeProcessTerminationFailed(let remaining) {
            XCTAssertTrue(remaining.first?.contains("새로 실행된 CLI") == true)
        } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(state.signals().contains { $0.pid == 302 || $0.signal == .forceKill })
    }

    func testReusedPIDIsNotKilled() async {
        let replacement = ProcessSummary(
            pid: 300, parentPID: 200, executable: "/tmp/codex", isOfficialAppProcess: false,
            blocksSwitch: true, instanceIdentity: instance(300, birth: 2)
        )
        let state = ForceControlState(initial: tree(), respawnAfterTermination: replacement)
        do {
            try await controller(state).closeConflictingProcesses(
                officialAppPath: nil, forceKillApproved: true,
                interruptGracePeriod: .zero, terminationTimeout: .zero, forceKillTimeout: .zero, pollInterval: .zero
            )
            XCTFail("Reused PID must not inherit approval")
        } catch {}
        XCTAssertFalse(state.signals().contains { $0.signal == .forceKill })
    }

    func testIdentityIsRecheckedImmediatelyBeforeSendingSignal() async {
        let state = ForceControlState(initial: tree(), identityChangesAfterTerminate: true)
        do {
            try await controller(state).closeConflictingProcesses(
                officialAppPath: nil, forceKillApproved: true,
                interruptGracePeriod: .zero, terminationTimeout: .zero, forceKillTimeout: .zero, pollInterval: .zero
            )
            XCTFail("Stale scanner data must not authorize a different process instance")
        } catch {}
        XCTAssertFalse(state.signals().contains { $0.signal == .forceKill })
    }

    func testMissingBirthIdentityRefusesAllSignals() async {
        let state = ForceControlState(initial: [ProcessSummary(
            pid: 300, parentPID: 200, executable: "/tmp/codex", isOfficialAppProcess: false, blocksSwitch: true
        )])
        do {
            try await controller(state).closeConflictingProcesses(officialAppPath: nil, forceKillApproved: true)
            XCTFail("Unknown process instance must not receive a signal")
        } catch {}
        XCTAssertTrue(state.signals().isEmpty)
    }

    /// Opt-in because process inspection/control requires an unsandboxed test run.
    /// All signaled processes belong to this temporary, harmless fixture.
    func testRealSupervisedCLIForceTerminationPreservesProducer() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CAS_RUN_PROCESS_FIXTURE_TESTS"] == "1")
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "fixture.c")
        let producerURL = root.appending(path: "producer")
        let cliURL = root.appending(path: "codex")
        let pidFile = root.appending(path: "pids")
        try """
        #include <signal.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <unistd.h>
        #include <sys/wait.h>
        int main(int argc, char **argv) {
            if (argc == 4) {
                pid_t child = fork();
                if (child == 0) { execl(argv[1], argv[1], argv[2], NULL); _exit(90); }
                waitpid(child, NULL, 0);
                for (;;) pause();
            }
            signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN);
            pid_t native = fork();
            if (native == 0) { for (;;) pause(); }
            FILE *out = fopen(argv[1], "w");
            if (!out) return 91;
            fprintf(out, "%d %d", getpid(), native); fclose(out);
            for (;;) pause();
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let build = try ProcessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/clang"),
            arguments: [source.path, "-o", cliURL.path]
        )
        XCTAssertEqual(build.exitCode, 0, build.output)
        try FileManager.default.copyItem(at: cliURL, to: producerURL)
        let producer = Process()
        producer.executableURL = producerURL
        producer.arguments = [cliURL.path, pidFile.path, "supervise"]
        producer.standardOutput = FileHandle.nullDevice
        producer.standardError = FileHandle.nullDevice
        try producer.run()
        var owned: [ProcessInstanceIdentity] = []
        let identityReader = DarwinProcessIdentityReader()
        defer {
            for identity in owned where identityReader.identity(for: identity.pid) == identity {
                Darwin.kill(identity.pid, SIGKILL)
            }
            if producer.isRunning { producer.terminate() }
            // Foundation waitUntilExit can hang after an async task changes threads.
            let deadline = Date().addingTimeInterval(2)
            while producer.isRunning && Date() < deadline { usleep(10_000) }
        }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: pidFile.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let pids = try String(contentsOf: pidFile, encoding: .utf8).split(separator: " ").compactMap { Int32($0) }
        XCTAssertEqual(pids.count, 2)
        owned = pids.compactMap { identityReader.identity(for: $0) }
        XCTAssertEqual(owned.count, 2)
        let producerIdentity = try XCTUnwrap(identityReader.identity(for: producer.processIdentifier))
        let scanner = OwnedFixtureScanner(pids: Set(pids))
        XCTAssertEqual(try scanner.scan(officialAppPath: nil).first?.terminationTargets.count, 2)
        try await CodexProcessController(scanner: scanner).closeConflictingProcesses(
            officialAppPath: nil, forceKillApproved: true,
            interruptGracePeriod: .milliseconds(50), terminationTimeout: .milliseconds(100),
            forceKillTimeout: .seconds(2), pollInterval: .milliseconds(20)
        )
        XCTAssertTrue(try scanner.scan(officialAppPath: nil).isEmpty)
        XCTAssertEqual(identityReader.identity(for: producer.processIdentifier), producerIdentity)
        XCTAssertTrue(producer.isRunning)
    }

    private func instance(_ pid: Int32, birth: UInt64 = 1) -> ProcessInstanceIdentity {
        ProcessInstanceIdentity(pid: pid, startSeconds: birth, startMicroseconds: UInt64(pid))
    }

    private func tree() -> [ProcessSummary] {
        [ProcessSummary(pid: 300, parentPID: 200, executable: "/tmp/codex", isOfficialAppProcess: false,
                        blocksSwitch: true, instanceIdentity: instance(300), terminationTargets: [instance(300), instance(301)])]
    }

    private func controller(_ state: ForceControlState) -> CodexProcessController {
        CodexProcessController(scanner: state, signalSender: state, identityReader: state)
    }
}

private struct OwnedFixtureScanner: CodexProcessScanning {
    let pids: Set<Int32>
    func scan(officialAppPath: String?) throws -> [ProcessSummary] {
        // The test runner may itself descend from the desktop's bundled Codex.
        // Classify that app as official, as the production coordinator does.
        try CodexProcessScanner().scan(officialAppPath: officialAppPath ?? OfficialAppLocator().locate()?.path)
            .filter { pids.contains($0.pid) }
    }
}

private struct ForceSignal: Equatable {
    let signal: ProcessTerminationSignal
    let pid: Int32
    init(_ signal: ProcessTerminationSignal, _ pid: Int32) { self.signal = signal; self.pid = pid }
}

private final class ForceControlState: CodexProcessScanning, ProcessSignaling, ProcessIdentityReading, @unchecked Sendable {
    private let lock = NSLock()
    private var blockers: [ProcessSummary]
    private var recorded: [ForceSignal] = []
    private let respawnAfterTermination: ProcessSummary?
    private let identityChangesAfterTerminate: Bool

    init(initial: [ProcessSummary], respawnAfterTermination: ProcessSummary? = nil, identityChangesAfterTerminate: Bool = false) {
        blockers = initial
        self.respawnAfterTermination = respawnAfterTermination
        self.identityChangesAfterTerminate = identityChangesAfterTerminate
    }

    func scan(officialAppPath: String? = nil) -> [ProcessSummary] {
        lock.withLock { blockers }
    }

    func signals() -> [ForceSignal] { lock.withLock { recorded } }

    func identity(for pid: Int32) -> ProcessInstanceIdentity? {
        lock.withLock {
            guard let identity = blockers.flatMap({ [$0.instanceIdentity].compactMap { $0 } + $0.terminationTargets })
                .first(where: { $0.pid == pid }) else { return nil }
            if identityChangesAfterTerminate && recorded.contains(where: { $0.signal == .terminate }) {
                return ProcessInstanceIdentity(pid: pid, startSeconds: identity.startSeconds + 1, startMicroseconds: 0)
            }
            return identity
        }
    }

    func send(_ signal: ProcessTerminationSignal, to pid: Int32) throws {
        lock.withLock {
            recorded.append(.init(signal, pid))
            if signal == .terminate, let respawnAfterTermination { blockers = [respawnAfterTermination] }
            if signal == .forceKill {
                let survivors = blockers.flatMap { [$0.instanceIdentity].compactMap { $0 } + $0.terminationTargets }
                    .filter { $0.pid != pid }
                let identities = Set(survivors)
                blockers = identities.sorted(by: { $0.pid < $1.pid }).map {
                    ProcessSummary(pid: $0.pid, parentPID: 1, executable: "/tmp/codex", isOfficialAppProcess: false,
                                   blocksSwitch: true, instanceIdentity: $0, terminationTargets: [$0])
                }
            }
        }
    }
}
