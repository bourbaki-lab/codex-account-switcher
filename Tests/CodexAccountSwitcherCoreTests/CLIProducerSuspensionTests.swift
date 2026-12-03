import Darwin
import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

final class CLIProducerSuspensionTests: XCTestCase {
    func testScannerIdentifiesOnlyImmediateDedicatedProducerAndKeepsCLIApprovalSeparate() {
        let sample = """
        200 1 /opt/homebrew/bin/node /Users/test/jobs/batch-worker.cjs
        300 200 node /opt/homebrew/bin/codex exec
        301 300 /opt/homebrew/bin/codex exec
        500 1 /Users/test/.venv/bin/python /Users/test/ingest/backfill_records.py
        600 500 node /opt/homebrew/bin/codex exec
        """
        let identities = Dictionary(uniqueKeysWithValues: [200, 300, 301, 500, 600].map { (Int32($0), identity(Int32($0))) })
        let found = CodexProcessScanner().parse(output: sample, officialAppPath: nil, identities: identities)
        XCTAssertEqual(found.compactMap(\.cliProducer).map(\.identity.pid), [200, 500])
        XCTAssertEqual(found[0].cliProducer?.scriptPath, "/Users/test/jobs/batch-worker.cjs")
        XCTAssertEqual(found[0].terminationTargets.map(\.pid), [300, 301])
        XCTAssertFalse(found.flatMap(\.terminationTargets).contains(identity(200)))
    }

    func testScannerExcludesShellSharedServerOfficialAppMissingIdentityAndOwnAncestors() {
        let own = getpid()
        let sample = """
        200 1 /bin/zsh /Users/test/worker.cjs
        300 200 /opt/homebrew/bin/codex exec
        400 1 /usr/local/bin/python3 /Users/test/serve/app.py
        500 400 /opt/homebrew/bin/codex exec
        600 1 /Applications/ChatGPT.app/Contents/MacOS/node /Users/test/worker.cjs
        700 600 /opt/homebrew/bin/codex exec
        800 1 /usr/local/bin/python3 /Users/test/worker.py
        900 800 /opt/homebrew/bin/codex exec
        1000 1 /usr/local/bin/python3 /Users/test/ancestor.py
        \(own) 1000 /tmp/CodexAccountSwitcher
        1100 1000 /opt/homebrew/bin/codex exec
        """
        let identities = Dictionary(uniqueKeysWithValues: [200, 300, 400, 500, 600, 700, 900, 1000, 1100].map { (Int32($0), identity(Int32($0))) })
        let found = CodexProcessScanner().parse(output: sample, officialAppPath: "/Applications/ChatGPT.app", identities: identities)
        XCTAssertTrue(found.compactMap(\.cliProducer).isEmpty)
    }

    func testEmptyApprovalDoesNotSignalAnything() throws {
        let lease = try CLIProducerSuspender(executableURL: nil).suspend(approved: [])
        try lease.validate()
        try lease.resume()
    }

    func testRelativeWorkerIsDetectedWithoutResolvingAgainstSwitcherDirectory() throws {
        let sample = """
        200 1 /Users/test/.venv/bin/python scripts/batch_pipeline.py --workers 4
        300 200 node /opt/homebrew/bin/codex exec
        301 300 /opt/homebrew/lib/node_modules/@openai/codex/vendor/bin/codex exec
        """
        let identities = Dictionary(uniqueKeysWithValues: [200, 300, 301].map { (Int32($0), identity(Int32($0))) })
        let found = CodexProcessScanner().parse(output: sample, officialAppPath: nil, identities: identities)
        let producer = try XCTUnwrap(found.first?.cliProducer)
        XCTAssertEqual(producer.identity.pid, 200)
        XCTAssertEqual(producer.scriptPath, "scripts/batch_pipeline.py")
        XCTAssertEqual(found.first?.terminationTargets.map(\.pid), [300, 301])
        XCTAssertFalse(found.flatMap(\.terminationTargets).contains(identity(200)))

        let controller = ProducerStateFake(states: [200: CLIProducerProcessState(
            identity: identity(200), parentPID: 1, isStopped: false,
            arguments: ["/Users/test/.venv/bin/python", "scripts/batch_pipeline.py", "--workers", "4"]
        )])
        let transaction = CLIProducerStopTransaction(controller: controller)
        try transaction.begin([producer], protectedPIDs: [])
        try transaction.validate([producer])
        try transaction.resume()
        XCTAssertEqual(controller.signals, ["stop:200", "resume:200"])
    }

    func testRelativePathsKeepUnsafeProducerFormsExcluded() {
        for script in ["../worker.py", "scripts/../worker.py", "-worker.py", "", "scripts/app.py", "server.py", "Tool.app/worker.py"] {
            XCTAssertNil(CLIProducerDescriptor.detect(identity: identity(200),
                arguments: ["/usr/bin/python3", script]), script)
        }
        for arguments in [["/usr/bin/python3", "-m", "worker"], ["/usr/bin/python3", "-c", "worker.py"],
                          ["/bin/zsh", "scripts/worker.py"], ["python3", "scripts/worker.py"]] {
            XCTAssertNil(CLIProducerDescriptor.detect(identity: identity(200), arguments: arguments))
        }
        XCTAssertEqual(CLIProducerDescriptor.detect(identity: identity(200),
            arguments: ["/usr/bin/python3", "./scripts/worker.py"])?.scriptPath, "./scripts/worker.py")
    }

    func testApprovalCannotTransferToReusedPIDOrDifferentScript() {
        for state in [
            state(200, birth: 2),
            CLIProducerProcessState(identity: identity(200), parentPID: 1, isStopped: false,
                                    arguments: ["/opt/homebrew/bin/node", "/Users/test/other.cjs"])
        ] {
            let controller = ProducerStateFake(states: [200: state])
            let transaction = CLIProducerStopTransaction(controller: controller)
            XCTAssertThrowsError(try transaction.begin([descriptor(200)], protectedPIDs: []))
            XCTAssertTrue(controller.signals.isEmpty)
        }
    }

    func testPreexistingStoppedProducerIsNeverResumed() throws {
        let controller = ProducerStateFake(states: [200: state(200, stopped: true)])
        let transaction = CLIProducerStopTransaction(controller: controller)
        try transaction.begin([descriptor(200)], protectedPIDs: [])
        try transaction.validate([descriptor(200)])
        try transaction.resume()
        XCTAssertTrue(controller.signals.isEmpty)
        XCTAssertTrue(controller.state(for: 200)?.isStopped == true)
    }

    func testLaterStopFailureResumesEarlierProducer() {
        let controller = ProducerStateFake(states: [200: state(200), 300: state(300)], refuseStop: 300)
        let transaction = CLIProducerStopTransaction(controller: controller)
        XCTAssertThrowsError(try transaction.begin([descriptor(200), descriptor(300)], protectedPIDs: []))
        XCTAssertEqual(controller.signals, ["stop:200", "stop:300", "resume:200"])
        XCTAssertFalse(controller.state(for: 200)?.isStopped == true)
    }

    func testProtectedAncestorCannotBePaused() {
        let controller = ProducerStateFake(states: [200: state(200)])
        let transaction = CLIProducerStopTransaction(controller: controller)
        XCTAssertThrowsError(try transaction.begin([descriptor(200)], protectedPIDs: [200]))
        XCTAssertTrue(controller.signals.isEmpty)
    }

    func testResumeDoesNotTouchReplacementPIDAndIsIdempotent() throws {
        let controller = ProducerStateFake(states: [200: state(200)])
        let transaction = CLIProducerStopTransaction(controller: controller)
        try transaction.begin([descriptor(200)], protectedPIDs: [])
        controller.replace(state(200, birth: 2, stopped: true))
        XCTAssertThrowsError(try transaction.validate([descriptor(200)]))
        try transaction.resume()
        try transaction.resume()
        XCTAssertEqual(controller.signals, ["stop:200"])
    }

    func testResumeFailureRemainsOwnedForRetry() throws {
        let controller = ProducerStateFake(states: [200: state(200)], refuseResumeOnce: true)
        let transaction = CLIProducerStopTransaction(controller: controller)
        try transaction.begin([descriptor(200)], protectedPIDs: [])
        XCTAssertThrowsError(try transaction.resume())
        try transaction.resume()
        XCTAssertEqual(controller.signals, ["stop:200", "resume:200", "resume:200"])
        XCTAssertFalse(controller.state(for: 200)?.isStopped == true)
    }

    func testExternallyReplacedScriptDoesNotInheritResumeApproval() throws {
        let controller = ProducerStateFake(states: [200: state(200)])
        let transaction = CLIProducerStopTransaction(controller: controller)
        try transaction.begin([descriptor(200)], protectedPIDs: [])
        controller.replace(CLIProducerProcessState(identity: identity(200), parentPID: 1, isStopped: true,
                                                   arguments: ["/opt/homebrew/bin/node", "/Users/test/other.cjs"]))
        XCTAssertThrowsError(try transaction.validate([descriptor(200)]))
        try transaction.resume()
        XCTAssertEqual(controller.signals, ["stop:200"])
    }

    /// Only creates/signals a temporary C producer and its child; no live application jobs.
    func testRealRespawningProducerPausesAndResumesAfterLeaseReleaseOwnerDeathAndTimeout() async throws {
        try await verifyRealProducerLease(relativeScript: false)
    }

    func testRealRelativeProducerPausesAndResumesAfterLeaseReleaseOwnerDeathAndTimeout() async throws {
        try await verifyRealProducerLease(relativeScript: true)
    }

    private func verifyRealProducerLease(relativeScript: Bool) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CAS_RUN_PROCESS_FIXTURE_TESTS"] == "1")
        let fixture = try ProducerFixture(relativeScript: relativeScript)
        defer { fixture.cleanup() }
        let descriptor = try await fixture.start()
        // Inspect only our fixture. A global scan can intentionally collapse it
        // under the Codex CLI that launched the test runner.
        let state = try XCTUnwrap(DarwinCLIProducerController().state(for: descriptor.identity.pid))
        let detected = CLIProducerDescriptor.detect(identity: state.identity, arguments: state.arguments)
        XCTAssertEqual(detected, descriptor)
        let originalChild = try await fixture.childIdentity()
        let lease = try CLIProducerSuspender(executableURL: fixture.helperURL, maximumPause: 5).suspend(approved: [descriptor])
        try lease.validate()
        XCTAssertTrue(DarwinCLIProducerController().state(for: descriptor.identity.pid)?.isStopped == true)
        fixture.killOwned(originalChild)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try fixture.recordedChildPID(), originalChild.pid, "Stopped producer must not respawn a CLI")
        try lease.resume()
        try lease.resume()
        let secondChild = try await fixture.childIdentity(excluding: originalChild.pid)
        XCTAssertNotEqual(secondChild.pid, originalChild.pid)
        XCTAssertFalse(DarwinCLIProducerController().state(for: descriptor.identity.pid)?.isStopped == true)

        // A separate owner deliberately crashes; its watchdog must release the stopped producer.
        let owner = try fixture.startLeaseOwner(descriptor)
        try await fixture.waitForStopped(true)
        let ownerIdentity = try XCTUnwrap(DarwinProcessIdentityReader().identity(for: owner.processIdentifier))
        fixture.killOwned(ownerIdentity)
        for _ in 0..<100 where owner.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(owner.isRunning)
        try await fixture.waitForStopped(false)
        XCTAssertEqual(DarwinProcessIdentityReader().identity(for: descriptor.identity.pid), descriptor.identity)

        let expiring = try CLIProducerSuspender(executableURL: fixture.helperURL, maximumPause: 0.3).suspend(approved: [descriptor])
        try expiring.validate()
        try await fixture.waitForStopped(false)
        XCTAssertThrowsError(try expiring.validate())
        try expiring.resume()
    }

    private func identity(_ pid: Int32, birth: UInt64 = 1) -> ProcessInstanceIdentity {
        ProcessInstanceIdentity(pid: pid, startSeconds: birth, startMicroseconds: UInt64(pid))
    }

    private func descriptor(_ pid: Int32) -> CLIProducerDescriptor {
        CLIProducerDescriptor(identity: identity(pid), executable: "/opt/homebrew/bin/node", scriptPath: "/Users/test/worker.cjs")
    }

    private func state(_ pid: Int32, birth: UInt64 = 1, stopped: Bool = false) -> CLIProducerProcessState {
        CLIProducerProcessState(identity: identity(pid, birth: birth), parentPID: 1, isStopped: stopped,
                                arguments: ["/opt/homebrew/bin/node", "/Users/test/worker.cjs"])
    }
}

private final class ProducerStateFake: CLIProducerProcessControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [Int32: CLIProducerProcessState]
    private var history: [String] = []
    private let refuseStop: Int32?
    private var refuseResumeOnce: Bool
    var signals: [String] { lock.withLock { history } }

    init(states: [Int32: CLIProducerProcessState], refuseStop: Int32? = nil, refuseResumeOnce: Bool = false) {
        self.states = states; self.refuseStop = refuseStop; self.refuseResumeOnce = refuseResumeOnce
    }

    func state(for pid: Int32) -> CLIProducerProcessState? { lock.withLock { states[pid] } }
    func replace(_ state: CLIProducerProcessState) { lock.withLock { states[state.identity.pid] = state } }
    func stop(_ identity: ProcessInstanceIdentity) throws {
        try lock.withLock {
            history.append("stop:\(identity.pid)")
            if identity.pid == refuseStop { throw SwitcherError.fileOperation("fixture stop denied") }
            setStopped(true, identity)
        }
    }
    func resume(_ identity: ProcessInstanceIdentity) throws {
        try lock.withLock {
            history.append("resume:\(identity.pid)")
            if refuseResumeOnce { refuseResumeOnce = false; throw SwitcherError.fileOperation("fixture resume denied") }
            setStopped(false, identity)
        }
    }
    private func setStopped(_ stopped: Bool, _ identity: ProcessInstanceIdentity) {
        guard let old = states[identity.pid], old.identity == identity else { return }
        states[identity.pid] = CLIProducerProcessState(identity: identity, parentPID: old.parentPID,
                                                      isStopped: stopped, arguments: old.arguments)
    }
}

private final class ProducerFixture {
    let root: URL
    let helperURL: URL
    private let producer = Process()
    private let pidFile: URL
    private var producerIdentity: ProcessInstanceIdentity?
    private var ownedChildren: [ProcessInstanceIdentity] = []

    init(relativeScript: Bool = false) throws {
        root = try TestFixtures.temporaryDirectory()
        helperURL = root.appending(path: "lease-helper")
        pidFile = root.appending(path: "child.pid")
        let source = root.appending(path: "fixture.c")
        let cli = root.appending(path: "codex")
        let node = root.appending(path: "node")
        let script = root.appending(path: "fixture-worker.cjs")
        try Data().write(to: script)
        try """
        #include <signal.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>
        #include <sys/wait.h>
        int main(int argc, char **argv) {
          if (argc == 2) { signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN); for (;;) pause(); }
          for (;;) {
            pid_t child = fork();
            if (child == 0) { execl(argv[2], argv[2], "child", NULL); _exit(90); }
            FILE *f = fopen(argv[3], "w"); if (!f) return 91;
            fprintf(f, "%d", child); fclose(f);
            waitpid(child, NULL, 0);
            usleep(10000);
          }
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let build = try ProcessRunner().run(executable: URL(fileURLWithPath: "/usr/bin/clang"), arguments: [source.path, "-o", cli.path])
        guard build.exitCode == 0 else { throw SwitcherError.fileOperation("Fixture compilation failed") }
        try FileManager.default.copyItem(at: cli, to: node)
        producer.executableURL = node
        producer.currentDirectoryURL = root
        producer.arguments = [relativeScript ? "./fixture-worker.cjs" : script.path, cli.path, pidFile.path]
        producer.standardOutput = FileHandle.nullDevice
        producer.standardError = FileHandle.nullDevice
        try compileHelper()
    }

    func start() async throws -> CLIProducerDescriptor {
        try producer.run()
        let identity = try XCTUnwrap(DarwinProcessIdentityReader().identity(for: producer.processIdentifier))
        producerIdentity = identity
        _ = try await childIdentity()
        return CLIProducerDescriptor(identity: identity, executable: try XCTUnwrap(producer.executableURL).path,
                                     scriptPath: try XCTUnwrap(producer.arguments?.first))
    }

    func recordedChildPID() throws -> Int32 {
        let text = try String(contentsOf: pidFile, encoding: .utf8)
        guard let pid = Int32(text) else { throw SwitcherError.fileOperation("Fixture PID is not ready") }
        return pid
    }

    func childIdentity(excluding oldPID: Int32? = nil) async throws -> ProcessInstanceIdentity {
        for _ in 0..<200 {
            if let pid = try? recordedChildPID(), pid != oldPID,
               let identity = DarwinProcessIdentityReader().identity(for: pid) {
                ownedChildren.append(identity)
                return identity
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SwitcherError.fileOperation("Fixture child did not start")
    }

    func startLeaseOwner(_ descriptor: CLIProducerDescriptor) throws -> Process {
        let input = root.appending(path: "producer.json")
        try JSONEncoder().encode(descriptor).write(to: input)
        let process = Process()
        process.executableURL = helperURL
        process.arguments = [input.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    func waitForStopped(_ stopped: Bool) async throws {
        for _ in 0..<300 {
            if DarwinCLIProducerController().state(for: producer.processIdentifier)?.isStopped == stopped { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SwitcherError.fileOperation("Fixture producer stop state did not change")
    }

    func killOwned(_ identity: ProcessInstanceIdentity) {
        if DarwinProcessIdentityReader().identity(for: identity.pid) == identity { Darwin.kill(identity.pid, SIGKILL) }
    }

    func cleanup() {
        // Stop spawning first, then reap/remove every captured fixture child.
        if let producerIdentity { killOwned(producerIdentity) }
        for _ in 0..<100 where producer.isRunning { usleep(10_000) }
        if let pid = try? recordedChildPID(), let identity = DarwinProcessIdentityReader().identity(for: pid) {
            ownedChildren.append(identity)
        }
        for identity in ownedChildren { killOwned(identity) }
        try? FileManager.default.removeItem(at: root)
    }

    private func compileHelper() throws {
        var buildRoot = Bundle(for: CLIProducerSuspensionTests.self).bundleURL.deletingLastPathComponent()
        for _ in 0..<6 {
            if FileManager.default.fileExists(atPath: buildRoot.appending(path: "CodexAccountSwitcherCore.build").path) { break }
            buildRoot.deleteLastPathComponent()
        }
        let source = root.appending(path: "helper.swift")
        try """
        import Darwin
        import Foundation
        import CodexAccountSwitcherCore
        if let status = CLIProducerWatchdog.runIfRequested() { exit(status) }
        do {
          let descriptor = try JSONDecoder().decode(CLIProducerDescriptor.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
          let lease = try CLIProducerSuspender(executableURL: URL(fileURLWithPath: CommandLine.arguments[0]), maximumPause: 5).suspend(approved: [descriptor])
          withExtendedLifetime(lease) { while true { usleep(100000) } }
        } catch { exit(99) }
        """.write(to: source, atomically: true, encoding: .utf8)
        let objects = try FileManager.default.contentsOfDirectory(at: buildRoot.appending(path: "CodexAccountSwitcherCore.build"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "o" }.map(\.path)
        let result = try ProcessRunner().run(executable: URL(fileURLWithPath: "/usr/bin/swiftc"),
            arguments: ["-I", buildRoot.appending(path: "Modules").path, source.path] + objects
                + ["-framework", "AppKit", "-framework", "Security", "-framework", "ServiceManagement", "-o", helperURL.path])
        guard result.exitCode == 0 else { throw SwitcherError.fileOperation("Watchdog fixture helper compilation failed: " + result.output) }
    }
}
