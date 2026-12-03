import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

final class ProfileCredentialCoordinatorTests: XCTestCase {
    private static let binary = URL(fileURLWithPath: "/unused-fixture-binary")

    func testValidCredentialUsesLatestDesktopCacheWithoutRewritingVault() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let desktop = try Self.auth("desktop-new")
        try AtomicFileWriter().write(desktop, to: fixture.paths.authFile)
        let coordinator = fixture.coordinator { _, _, _ in
            throw SwitcherError.fileOperation("A valid credential must not invoke a probe")
        }

        let credential = try await coordinator.credential(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary)
        XCTAssertEqual(credential, try RelayCredentialCommand.extract(desktop))
        let saved = try await fixture.store.secret(for: fixture.id)
        XCTAssertEqual(saved.authCache, fixture.original)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), desktop)
    }

    func testConcurrentExpiredConsumersPerformOnlyOneRefresh() async throws {
        let fixture = try await Fixture(expired: true)
        defer { fixture.remove() }
        let refreshed = try Self.auth("refreshed")
        let probe = SuspendedProbe(results: [refreshed])
        let firstCoordinator = fixture.coordinator(probe.read)
        let secondCoordinator = fixture.coordinator(probe.read)
        let first = Task.detached { try await firstCoordinator.credential(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary) }
        await probe.waitForFirstRequest()
        let second = Task.detached { try await secondCoordinator.credential(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary) }
        await probe.release()

        let firstValue = try await first.value
        let secondValue = try await second.value
        XCTAssertEqual(firstValue, try RelayCredentialCommand.extract(refreshed))
        XCTAssertEqual(secondValue, firstValue)
        let calls = await probe.calls()
        XCTAssertEqual(calls.inputs.map(\.authCache), [fixture.original])
        XCTAssertEqual(calls.forceRefresh, [true])
    }

    func testCredentialWaitsForQuotaTransactionAndUsesItsRefreshedCache() async throws {
        let fixture = try await Fixture(expired: true)
        defer { fixture.remove() }
        let refreshed = try Self.auth("quota-refreshed")
        let probe = SuspendedProbe(results: [refreshed])
        let quotaCoordinator = fixture.coordinator(probe.read)
        let credentialCoordinator = fixture.coordinator(probe.read)
        let quota = Task.detached { try await quotaCoordinator.probe(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary) }
        await probe.waitForFirstRequest()
        let credential = Task.detached { try await credentialCoordinator.credential(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary) }
        await probe.release()

        _ = try await quota.value
        let actual = try await credential.value
        XCTAssertEqual(actual, try RelayCredentialCommand.extract(refreshed))
        let calls = await probe.calls()
        XCTAssertEqual(calls.forceRefresh, [false])
    }

    func testWaitingQuotaProbeReadsAfterRefreshRatherThanOverwritingWithStaleSnapshot() async throws {
        let fixture = try await Fixture(expired: true)
        defer { fixture.remove() }
        let firstRefresh = try Self.auth("refresh-one")
        let secondRefresh = try Self.auth("refresh-two")
        let probe = SuspendedProbe(results: [firstRefresh, secondRefresh])
        let credentialCoordinator = fixture.coordinator(probe.read)
        let quotaCoordinator = fixture.coordinator(probe.read)
        let credential = Task.detached { try await credentialCoordinator.credential(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary) }
        await probe.waitForFirstRequest()
        let quota = Task.detached { try await quotaCoordinator.probe(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary) }
        await probe.release()

        _ = try await credential.value
        _ = try await quota.value
        let calls = await probe.calls()
        XCTAssertEqual(calls.inputs.map(\.authCache), [fixture.original, firstRefresh])
        XCTAssertEqual(calls.forceRefresh, [true, false])
        let saved = try await fixture.store.secret(for: fixture.id)
        XCTAssertEqual(saved.authCache, secondRefresh)
    }

    func testProbeUsesAndPreservesTheDesktopCacheRefreshedDuringProbe() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let desktopBefore = try Self.auth("desktop-before")
        let desktopAfter = try Self.auth("desktop-after")
        try AtomicFileWriter().write(desktopBefore, to: fixture.paths.authFile)
        let probe = SuspendedProbe(results: [desktopBefore])
        let coordinator = fixture.coordinator(probe.read)
        let pending = Task.detached { try await coordinator.probe(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary) }
        await probe.waitForFirstRequest()
        try AtomicFileWriter().write(desktopAfter, to: fixture.paths.authFile)
        await probe.release()

        let result = try await pending.value
        let calls = await probe.calls()
        XCTAssertEqual(calls.inputs.map(\.authCache), [desktopBefore])
        XCTAssertEqual(result.refreshedAuthCache, desktopAfter)
        let saved = try await fixture.store.secret(for: fixture.id)
        XCTAssertEqual(saved.authCache, desktopAfter)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), desktopAfter)
    }

    func testExpiredDesktopCredentialIsNeverRefreshedByRelay() async throws {
        let fixture = try await Fixture(expired: true)
        defer { fixture.remove() }
        try AtomicFileWriter().write(fixture.original, to: fixture.paths.authFile)
        let coordinator = fixture.coordinator { _, _, _ in
            XCTFail("Desktop credentials must be refreshed only by the desktop")
            throw SwitcherError.fileOperation("Unexpected probe")
        }
        do {
            _ = try await coordinator.credential(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary)
            XCTFail("Expired desktop cache should fail closed")
        } catch SwitcherError.targetAuthenticationRejected { }
        let saved = try await fixture.store.secret(for: fixture.id)
        XCTAssertEqual(saved.authCache, fixture.original)
    }

    func testActiveDesktopProbeUsesReadOnlyTransportAndNeverStartsIsolatedCLI() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try AtomicFileWriter().write(fixture.original, to: fixture.paths.authFile)
        let desktop = SuspendedProbe(results: [fixture.original])
        await desktop.release()
        let coordinator = ProfileCredentialCoordinator(paths: fixture.paths, store: fixture.store,
                                                        desktopProbe: desktop.read) { _, _, _ in
            XCTFail("Active desktop probe must not start the isolated CLI")
            throw SwitcherError.fileOperation("Unexpected isolated CLI probe")
        }
        _ = try await coordinator.probe(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary)
        let calls = await desktop.calls()
        XCTAssertEqual(calls.forceRefresh, [false])
    }

    func testDeletionRejectsSelectedProfileUntilConversationSelectionIsCleared() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let thread = UUID().uuidString.lowercased()
        let routing = AccountRoutingStore(paths: fixture.paths)
        try routing.select(profileID: fixture.id, threadID: thread)
        let coordinator = ProfileCredentialCoordinator(paths: fixture.paths, store: fixture.store)
        do {
            try await coordinator.delete(profileID: fixture.id)
            XCTFail("Selected profile must not be deleted")
        } catch SwitcherError.fileOperation(let message) {
            XCTAssertTrue(message.contains("1개"))
            XCTAssertTrue(message.contains(String(thread.prefix(8))))
        }
        let stillPresent = try await fixture.store.secret(for: fixture.id)
        XCTAssertEqual(stillPresent.authCache, fixture.original)
        try routing.select(profileID: nil, threadID: thread)
        try await coordinator.delete(profileID: fixture.id)
        let profiles = try await fixture.store.loadProfiles()
        XCTAssertTrue(profiles.isEmpty)
    }

    func testLockWaitIsBoundedAndDoesNotReadOrProbeBeforeLockAcquisition() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let lock = try SwitchLock.acquire(at: fixture.paths.switchLockFile)
        defer { withExtendedLifetime(lock) {} }
        let coordinator = ProfileCredentialCoordinator(paths: fixture.paths, store: fixture.store,
                                                        lockTimeout: .milliseconds(100)) { _, _, _ in
            XCTFail("Probe must not start while another transaction holds the lock")
            throw SwitcherError.fileOperation("Unexpected probe")
        }
        do {
            _ = try await coordinator.credential(profileID: fixture.id, binaryURL: ProfileCredentialCoordinatorTests.binary)
            XCTFail("Busy lock must time out")
        } catch SwitcherError.switchAlreadyInProgress { }
    }

    private static func auth(_ label: String, expired: Bool = false) throws -> Data {
        let expiry = Date().timeIntervalSince1970 + (expired ? -600 : 3600)
        let claims = try JSONSerialization.data(withJSONObject: ["exp": expiry, "fixture": label])
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return try JSONSerialization.data(withJSONObject: ["auth_mode": "chatgpt", "tokens": [
            "access_token": "header.\(claims).signature", "account_id": "fixture-account",
            "refresh_token": "fixture-refresh-\(label)"
        ]])
    }

    private struct Fixture: Sendable {
        let root: URL
        let paths: SwitcherPaths
        let store: EncryptedProfileStore
        let id: UUID
        let original: Data
        init(expired: Bool = false) async throws {
            root = try TestFixtures.temporaryDirectory()
            paths = TestFixtures.paths(root: root)
            store = EncryptedProfileStore(paths: paths, vault: CryptoVault(keyStore: MemoryKeyStore()))
            id = UUID()
            original = try ProfileCredentialCoordinatorTests.auth("stored", expired: expired)
            try await store.save(profile: AccountProfile(id: id, displayName: "fixture"),
                                 secret: ProfileSecret(authCache: original, accountEmail: "fixture@example.test", planType: "pro"))
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func coordinator(_ probe: @escaping ProfileCredentialCoordinator.Probe) -> ProfileCredentialCoordinator {
            ProfileCredentialCoordinator(paths: paths, store: store, probe: probe)
        }
    }

    private actor SuspendedProbe {
        let results: [Data]
        var inputs: [ProfileSecret] = []
        var forceRefresh: [Bool] = []
        var started: CheckedContinuation<Void, Never>?
        var releaseGate: CheckedContinuation<Void, Never>?
        var released = false
        init(results: [Data]) { self.results = results }
        func waitForFirstRequest() async {
            if !inputs.isEmpty { return }
            await withCheckedContinuation { started = $0 }
        }
        func release() { released = true; releaseGate?.resume(); releaseGate = nil }
        func calls() -> (inputs: [ProfileSecret], forceRefresh: [Bool]) { (inputs, forceRefresh) }
        func read(_ secret: ProfileSecret, _ binary: URL, _ force: Bool) async throws -> ProfileRateLimitProbeResult {
            inputs.append(secret)
            forceRefresh.append(force)
            let index = inputs.count - 1
            if index == 0 {
                started?.resume(); started = nil
                if !released { await withCheckedContinuation { releaseGate = $0 } }
            }
            guard index < results.count else { throw SwitcherError.fileOperation("Unexpected extra refresh") }
            return ProfileRateLimitProbeResult(
                account: AccountIdentity(type: "chatgpt", email: secret.accountEmail, planType: "pro", requiresOpenAIAuth: true),
                rateLimits: AccountRateLimits(limitID: "fixture", planType: "pro", primary: nil, secondary: nil),
                refreshedAuthCache: results[index]
            )
        }
    }
}
