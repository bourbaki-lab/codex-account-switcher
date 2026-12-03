import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

final class IntegrationSwitchTests: XCTestCase {
    @MainActor
    func testDesktopAccountSwitchPreservesSidebarAfterFinalShutdownFlush() async throws {
        let fixture = try await makeCoordinatorFixture(rendererState: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let app = FakeOfficialAppController(onLaunch: { _ in try ProjectStateFixtures.select("b", paths: fixture.paths) })
        app.onQuit = {
            var state = try ProjectStateFixtures.read(fixture.paths)
            state["pinned-project-ids"] = ["p1", "p2"]
            try ProjectStateFixtures.write(state, paths: fixture.paths)
            try ProjectStateFixtures.select(nil, paths: fixture.paths)
        }
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB]), appController: app)
        var phases: [SwitchPhase] = []
        _ = try await coordinator.switchAccount(to: fixture.accountB.id) { phases.append($0) }
        XCTAssertTrue(phases.contains(.preservingProjectState))
        XCTAssertTrue(phases.contains(.verifyingProjectState))
        XCTAssertEqual(phases.last, .completed)
        let state = try ProjectStateFixtures.read(fixture.paths)
        XCTAssertEqual(state["pinned-project-ids"] as? [String], ["p1", "p2"])
        XCTAssertEqual((state["thread-project-assignments"] as! [String: [String: String]])["t1"]?["projectId"], "p1")
        XCTAssertEqual(try Data(contentsOf: fixture.paths.codexHome.appending(path: "sessions/2026/08/session.jsonl")), Data("session-stable".utf8))
    }

    @MainActor
    func testDesktopIgnoringTargetRendererCannotReportCompletedAndRollsBack() async throws {
        let fixture = try await makeCoordinatorFixture(rendererState: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try Data(contentsOf: fixture.paths.codexHome.appending(path: ".codex-global-state.json"))
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB, fixture.identityA]),
            appController: FakeOfficialAppController())
        var phases: [SwitchPhase] = []
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { phases.append($0) }
            XCTFail("Authentication alone is not desktop/project continuity")
        } catch SwitcherError.fileOperation { }
        XCTAssertTrue(phases.contains(.verifyingProjectState))
        XCTAssertTrue(phases.contains(.rollingBack))
        XCTAssertFalse(phases.contains(.completed))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.codexHome.appending(path: ".codex-global-state.json")), original)
    }

    @MainActor
    func testSidebarStateRollsBackWhenDesktopLaunchFails() async throws {
        let fixture = try await makeCoordinatorFixture(rendererState: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try Data(contentsOf: fixture.paths.codexHome.appending(path: ".codex-global-state.json"))
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityA]),
            appController: FakeOfficialAppController(failedLaunchCalls: [1]))
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("Failed launch must roll back")
        } catch FakeCoordinatorError.launchFailed { }
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.codexHome.appending(path: ".codex-global-state.json")), original)
    }

    @MainActor
    func testSidebarRollbackFailureStillRestoresPreviousCredentials() async throws {
        let fixture = try await makeCoordinatorFixture(rendererState: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let app = FakeOfficialAppController(onLaunch: { count in
            if count == 1 {
                try Data("external corruption".utf8).write(to: fixture.paths.codexHome.appending(path: ".codex-global-state.json"))
                throw FakeCoordinatorError.launchFailed
            }
        })
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityA]), appController: app)
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("Settings rollback failure must be reported")
        } catch SwitcherError.rollbackFailed { }
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
    }

    @MainActor
    func testTarget401StopsBeforeAnyProcessOrSharedStateChanges() async throws {
        for quotaOnly in [false, true] {
            let fixture = try await makeCoordinatorFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let snapshotter = SessionSnapshotter(codexHome: fixture.paths.codexHome)
            let baseline = try snapshotter.capture()
            let probe = SequenceAccountProbe(results: [])
            let app = FakeOfficialAppController()
            let coordinator = makeCoordinator(
                fixture: fixture, probe: probe, appController: app,
                processScanner: MustNotScanProcesses(),
                targetProbe: FixtureTargetProbe(error: "workspace routing discovery unauthorized (401)", quotaOnly: quotaOnly)
            )
            var phases: [SwitchPhase] = []
            do {
                _ = try await coordinator.switchAccount(to: fixture.accountB.id,
                    closeConflictingProcessesApproved: true, forceKillCLIApproved: true,
                    approvedCLIProducers: [producerFixture()]) { phases.append($0) }
                XCTFail("Invalid destination must fail without closing anything")
            } catch SwitcherError.targetAuthenticationRejected { }
            XCTAssertEqual(phases, [.checkingTargetAccount])
            XCTAssertTrue(app.isRunning(fixture.officialApp))
            XCTAssertEqual(app.launchCount, 0)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
            XCTAssertTrue(snapshotter.compare(baseline, try snapshotter.capture()).isUnchanged)
            let sharedReads = await probe.refreshTokenRequests()
            XCTAssertTrue(sharedReads.isEmpty)
            let active = try await fixture.store.loadProfiles().filter(\.isActive)
            XCTAssertEqual(active.map(\.id), [fixture.accountA.id])
        }
    }

    @MainActor
    func testTargetNetworkFailureDoesNotAskForReauthentication() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let app = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture, probe: SequenceAccountProbe(results: []),
            appController: app, processScanner: MustNotScanProcesses(),
            targetProbe: FixtureTargetProbe(error: "connection timed out"))
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("Server validation is required")
        } catch SwitcherError.appServer(let message) {
            XCTAssertEqual(message, "connection timed out")
        }
        XCTAssertTrue(app.isRunning(fixture.officialApp))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        for message in ["HTTP 429 quota exceeded", "HTTP 503", "request 1401 timed out"] {
            XCTAssertFalse(SwitcherError.isAuthenticationRejection(message))
        }
    }

    @MainActor
    func testTargetPreflightRotatedCredentialsAreUsedForSwitch() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let rotated = TestFixtures.authentication("account-b-rotated")
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB]),
            appController: FakeOfficialAppController(), targetProbe: FixtureTargetProbe(refreshed: rotated))
        _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), rotated)
        let saved = try await fixture.store.secret(for: fixture.accountB.id)
        XCTAssertEqual(saved.authCache, rotated)
    }

    func testTenSwitchesChangeOnlyAuthenticationAndKeepLogsSecretFree() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TestFixtures.paths(root: root)
        try TestFixtures.populateSharedState(paths)
        let writer = AtomicFileWriter()
        let vault = CryptoVault(keyStore: MemoryKeyStore())
        let store = EncryptedProfileStore(paths: paths, vault: vault)
        let accountA = AccountProfile(displayName: "Account A", maskedEmail: "a***@example.com", planType: "pro", isActive: true)
        let accountB = AccountProfile(displayName: "Account B", maskedEmail: "b***@example.com", planType: "pro")
        _ = try await store.save(
            profile: accountA,
            secret: ProfileSecret(authCache: TestFixtures.authentication("account-a"), accountEmail: "a@example.com", planType: "pro")
        )
        _ = try await store.save(
            profile: accountB,
            secret: ProfileSecret(authCache: TestFixtures.authentication("account-b"), accountEmail: "b@example.com", planType: "pro")
        )
        try writer.write(TestFixtures.authentication("account-a"), to: paths.authFile)

        let snapshotter = SessionSnapshotter(codexHome: paths.codexHome)
        let baseline = try snapshotter.capture()
        for index in 0..<10 {
            let target = index.isMultiple(of: 2) ? accountB.id : accountA.id
            let secret = try await store.secret(for: target)
            try AuthCacheValidator.validate(secret.authCache)
            try writer.write(secret.authCache, to: paths.authFile)
            XCTAssertEqual(try writer.permissions(of: paths.authFile), 0o600)
            XCTAssertTrue(snapshotter.compare(baseline, try snapshotter.capture()).isUnchanged)
        }

        XCTAssertEqual(try Data(contentsOf: paths.codexHome.appending(path: "history.jsonl")), Data("history-stable".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.codexHome.appending(path: "sessions/2026/08/session.jsonl")), Data("session-stable".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.codexHome.appending(path: "config.toml")), Data("config-stable".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.codexHome.appending(path: "skills/example/SKILL.md")), Data("skill-stable".utf8))

        let rawLog = "access_token=fixture-account-a refresh_token=refresh-account-a authorization=Bearer hidden"
        let safeLog = Redactor.redact(rawLog)
        let logURL = root.appending(path: "switch.log")
        try Data(safeLog.utf8).write(to: logURL)
        let persistedLog = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(persistedLog.contains("fixture-account-a"))
        XCTAssertFalse(persistedLog.contains("refresh-account-a"))
        XCTAssertFalse(persistedLog.contains("Bearer hidden"))
    }

    @MainActor
    func testDuplicateTargetCannotQuitAppOrReportSwitchComplete() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let directory = fixture.paths.profilesDirectory
        let source = directory.appending(path: "\(fixture.accountA.id.uuidString).casprofile")
        let target = directory.appending(path: "\(fixture.accountB.id.uuidString).casprofile")
        try Data(contentsOf: source).write(to: target)
        let probe = SequenceAccountProbe(results: [])
        let app = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: app)
        var phases: [SwitchPhase] = []
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { phases.append($0) }
            XCTFail("A duplicated target cannot be switched")
        } catch SwitcherError.accountVerificationFailed { }
        XCTAssertFalse(phases.contains(.quittingOfficialApp))
        XCTAssertFalse(phases.contains(.completed))
        XCTAssertEqual(app.launchCount, 0)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
    }

    @MainActor
    func testThreeAccountRoundTripPreservesAllThreeCredentials() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let c = AccountProfile(displayName: "Account C")
        let authC = TestFixtures.authentication("account-c")
        let identityC = AccountIdentity(type: "chatgpt", email: "c@example.com", planType: "pro", requiresOpenAIAuth: true)
        _ = try await fixture.store.save(profile: c, secret: ProfileSecret(authCache: authC, accountEmail: identityC.email, planType: "pro"))
        let probe = SequenceAccountProbe(results: [
            fixture.identityA, fixture.identityB, fixture.identityB,
            fixture.identityB, identityC, identityC,
            identityC, fixture.identityA, fixture.identityA
        ])
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: FakeOfficialAppController())
        for (target, auth, email) in [(fixture.accountB, fixture.authenticationB, "b@example.com"),
                                      (c, authC, "c@example.com"),
                                      (fixture.accountA, fixture.authenticationA, "a@example.com")] {
            let result = try await coordinator.switchAccount(to: target.id) { _ in }
            XCTAssertEqual(result.account.email, email)
            XCTAssertNotNil(result.rateLimits?.primary)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), auth)
            for (profile, expected) in [(fixture.accountA, fixture.authenticationA), (fixture.accountB, fixture.authenticationB), (c, authC)] {
                let secret = try await fixture.store.secret(for: profile.id)
                XCTAssertEqual(secret.authCache, expected)
            }
        }
        let groups = try await fixture.store.duplicateIdentityGroups()
        XCTAssertTrue(groups.isEmpty)
    }

    @MainActor
    func testServerQuotaFailureCannotReportSwitchComplete() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let probe = SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB, fixture.identityA], failsLimits: true)
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: FakeOfficialAppController())
        var phases: [SwitchPhase] = []
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { phases.append($0) }
            XCTFail("An authenticated quota failure cannot complete the switch")
        } catch SwitcherError.appServer { }
        XCTAssertFalse(phases.contains(.completed))
        XCTAssertTrue(phases.contains(.rollingBack))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        let savedB = try await fixture.store.secret(for: fixture.accountB.id)
        XCTAssertEqual(savedB.authCache, fixture.authenticationB)
    }

    @MainActor
    func testAccountChangingBackAfterLaunchCannotReportComplete() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let probe = SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityA, fixture.identityA])
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: FakeOfficialAppController())
        var phases: [SwitchPhase] = []
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { phases.append($0) }
            XCTFail("An account mismatch after launch cannot complete the switch")
        } catch SwitcherError.accountMismatch { }
        XCTAssertFalse(phases.contains(.completed))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
    }

    @MainActor
    func testStaleActiveFlagCannotOverwriteAnotherProfilesCredentials() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // The desktop was manually changed to A, but B is still marked active.
        try await fixture.store.markActive(fixture.accountB.id, identity: fixture.identityB)
        let probe = SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB])
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: FakeOfficialAppController())
        _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
        let savedA = try await fixture.store.secret(for: fixture.accountA.id)
        let savedB = try await fixture.store.secret(for: fixture.accountB.id)
        XCTAssertEqual(savedA.authCache, fixture.authenticationA)
        XCTAssertEqual(savedB.authCache, fixture.authenticationB)
        XCTAssertEqual(savedB.accountEmail, "b@example.com")
    }

    @MainActor
    func testNewCLIStopsSwitchBeforeOfficialAppQuit() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let probe = SequenceAccountProbe(results: [fixture.identityA])
        let app = FakeOfficialAppController()
        let coordinator = AccountSwitchCoordinator(
            paths: fixture.paths, officialApp: fixture.officialApp,
            profileStore: fixture.store, accountProbe: probe, targetAccountProbe: FixtureTargetProbe(), appController: app,
            processScanner: RespawningProcessScanner(), preflight: AlwaysAllowPreflight(),
            recoveryStore: RecoveryStore(paths: fixture.paths, vault: CryptoVault(keyStore: MemoryKeyStore()))
        )
        var phases: [SwitchPhase] = []
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id,
                closeConflictingProcessesApproved: true, forceKillCLIApproved: true) { phases.append($0) }
            XCTFail("A new CLI must not be ignored after snapshotting")
        } catch SwitcherError.activeProcessTerminationFailed { }
        XCTAssertFalse(phases.contains(.quittingOfficialApp))
        XCTAssertFalse(phases.contains(.replacingAuthentication))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        XCTAssertTrue(app.isRunning(fixture.officialApp))
        XCTAssertEqual(app.launchCount, 0)
    }

    @MainActor
    func testCoordinatorNeverForcesTokenRotationWhileDesktopIsRunning() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let probe = SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB])
        let appController = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: appController)

        let result = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
        let refreshRequests = await probe.refreshTokenRequests()
        let activeProfileID = try await fixture.store.loadProfiles().first(where: \.isActive)?.id

        XCTAssertEqual(result.account, fixture.identityB)
        XCTAssertEqual(refreshRequests, [false, false, false])
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationB)
        XCTAssertEqual(activeProfileID, fixture.accountB.id)
    }

    @MainActor
    func testCoordinatorRestoresPreviousAuthenticationWhenTargetVerificationFails() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let probe = SequenceAccountProbe(results: [fixture.identityA, nil, fixture.identityA])
        let appController = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: appController)
        var phases: [SwitchPhase] = []

        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { phases.append($0) }
            XCTFail("대상 계정 검증 실패에서 전환이 성공하면 안 됩니다")
        } catch SwitcherError.accountVerificationFailed {
            // Expected after a successful rollback.
        }

        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        let activeProfile = try await fixture.store.loadProfiles().first(where: \.isActive)
        XCTAssertEqual(activeProfile?.id, fixture.accountA.id)
        XCTAssertTrue(phases.contains(.rollingBack))
        XCTAssertEqual(appController.launchCount, 1)
    }

    @MainActor
    func testCoordinatorRestoresPreviousAuthenticationWhenOfficialAppRelaunchFails() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let probe = SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityA])
        let appController = FakeOfficialAppController(failedLaunchCalls: [1])
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: appController)

        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("공식 앱 재실행 실패에서 전환이 성공하면 안 됩니다")
        } catch FakeCoordinatorError.launchFailed {
            // Expected after a successful rollback and second launch.
        }

        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        let activeProfile = try await fixture.store.loadProfiles().first(where: \.isActive)
        XCTAssertEqual(activeProfile?.id, fixture.accountA.id)
        XCTAssertEqual(appController.launchCount, 2)
        XCTAssertTrue(appController.isRunning(fixture.officialApp))
    }

    @MainActor
    func testCoordinatorRollsAuthenticationBackWhenProtectedSessionIsDeleted() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let protectedSession = fixture.paths.codexHome.appending(path: "sessions/2026/08/session.jsonl")
        let probe = SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityA])
        let appController = FakeOfficialAppController { launchCall in
            if launchCall == 1 {
                try FileManager.default.removeItem(at: protectedSession)
            }
        }
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: appController)

        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("보호 세션 삭제를 성공으로 처리하면 안 됩니다")
        } catch SwitcherError.sessionFilesMissing(let paths) {
            XCTAssertTrue(paths.contains("sessions/2026/08/session.jsonl"))
        }

        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        let activeProfile = try await fixture.store.loadProfiles().first(where: \.isActive)
        XCTAssertEqual(activeProfile?.id, fixture.accountA.id)
    }

    @MainActor
    func testCoordinatorRejectsProtectedMutationDuringAuthenticationOnlyWindow() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let protectedSession = fixture.paths.codexHome.appending(path: "sessions/2026/08/session.jsonl")
        let probe = SequenceAccountProbe(
            results: [fixture.identityA, fixture.identityB, fixture.identityA],
            onRead: { call in
                if call == 2 {
                    try Data("unexpected-session-mutation".utf8).write(to: protectedSession)
                }
            }
        )
        let appController = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: appController)

        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("인증 교체 구간의 보호 상태 변경을 성공으로 처리하면 안 됩니다")
        } catch SwitcherError.protectedStateChangedDuringSwitch(let paths) {
            XCTAssertTrue(paths.contains("sessions/2026/08/session.jsonl"))
        }

        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        let activeProfile = try await fixture.store.loadProfiles().first(where: \.isActive)
        XCTAssertEqual(activeProfile?.id, fixture.accountA.id)
    }

    @MainActor
    func testCoordinatorReportsRollbackFailureWhenPreviousAccountCannotBeVerified() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let probe = SequenceAccountProbe(results: [fixture.identityA, nil, nil])
        let appController = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: appController)

        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("롤백 계정 재검증 실패를 성공으로 처리하면 안 됩니다")
        } catch SwitcherError.rollbackFailed(let message) {
            XCTAssertTrue(message.contains("롤백 후 계정이 인증되지 않았습니다"))
        }

        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        let activeProfile = try await fixture.store.loadProfiles().first(where: \.isActive)
        XCTAssertEqual(activeProfile?.id, fixture.accountA.id)
    }

    @MainActor
    func testCoordinatorDoesNotRewriteAuthenticationWhenRollbackQuitIsRefused() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let protectedSession = fixture.paths.codexHome.appending(path: "sessions/2026/08/session.jsonl")
        let probe = SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB])
        let appController = FakeOfficialAppController(normalQuitResults: [true, false]) { launchCall in
            if launchCall == 1 {
                try FileManager.default.removeItem(at: protectedSession)
            }
        }
        let coordinator = makeCoordinator(fixture: fixture, probe: probe, appController: appController)

        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { _ in }
            XCTFail("실행 중인 앱을 종료하지 못한 롤백은 실패해야 합니다")
        } catch SwitcherError.rollbackFailed(let message) {
            XCTAssertTrue(message.contains("정상 종료되지 않았습니다"))
        }

        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationB)
        let activeProfile = try await fixture.store.loadProfiles().first(where: \.isActive)
        XCTAssertEqual(activeProfile?.id, fixture.accountB.id)
    }

    @MainActor
    func testProducerApprovalIsRequiredBeforeAnyProcessOrAuthenticationChange() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let producer = producerFixture()
        let suspender = RecordingProducerSuspender()
        let app = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: []), appController: app,
            processScanner: FirstProducerScanner(producer: producer), producerSuspender: suspender)
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id,
                closeConflictingProcessesApproved: true, forceKillCLIApproved: true) { _ in }
            XCTFail("Stopping a producer requires its own exact-instance approval")
        } catch SwitcherError.producerPauseApprovalRequired(let requested, _) {
            XCTAssertEqual(requested, [producer])
        }
        XCTAssertEqual(suspender.suspended, [])
        XCTAssertEqual(suspender.lease.resumeCount, 0)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
        XCTAssertTrue(app.isRunning(fixture.officialApp))
    }

    @MainActor
    func testApprovedProducerResumesAfterSuccessfulSwitch() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let producer = producerFixture()
        let suspender = RecordingProducerSuspender()
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB]),
            appController: FakeOfficialAppController(),
            processScanner: FirstProducerScanner(producer: producer), producerSuspender: suspender)
        var phases: [SwitchPhase] = []
        _ = try await coordinator.switchAccount(to: fixture.accountB.id,
            closeConflictingProcessesApproved: true, forceKillCLIApproved: true,
            approvedCLIProducers: [producer]) { phases.append($0) }
        XCTAssertEqual(suspender.suspended, [producer])
        XCTAssertEqual(suspender.lease.resumeCount, 1)
        XCTAssertTrue(phases.contains(.completed))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationB)
    }

    @MainActor
    func testApprovedProducerBetweenCallsIsStillSuspended() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let producer = producerFixture()
        let suspender = RecordingProducerSuspender()
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, fixture.identityB, fixture.identityB]),
            appController: FakeOfficialAppController(),
            processScanner: StaticProcessScanner(), producerSuspender: suspender)
        var phases: [SwitchPhase] = []
        _ = try await coordinator.switchAccount(to: fixture.accountB.id,
            closeConflictingProcessesApproved: true, forceKillCLIApproved: true,
            approvedCLIProducers: [producer]) { phases.append($0) }
        XCTAssertEqual(suspender.suspended, [producer])
        XCTAssertEqual(suspender.lease.resumeCount, 1)
        XCTAssertTrue(phases.contains(.completed))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationB)
    }

    @MainActor
    func testApprovedProducerResumesAfterVerificationFailureAndRollback() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let producer = producerFixture()
        let suspender = RecordingProducerSuspender()
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, nil, fixture.identityA]),
            appController: FakeOfficialAppController(),
            processScanner: FirstProducerScanner(producer: producer), producerSuspender: suspender)
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id,
                closeConflictingProcessesApproved: true, forceKillCLIApproved: true,
                approvedCLIProducers: [producer]) { _ in }
            XCTFail("Invalid account cannot complete")
        } catch SwitcherError.accountVerificationFailed { }
        XCTAssertEqual(suspender.lease.resumeCount, 1)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
    }

    @MainActor
    func testProducerResumeFailureIsReportedAlongsideVerificationFailure() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let producer = producerFixture()
        let suspender = RecordingProducerSuspender(failsResume: true)
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA, nil, fixture.identityA]),
            appController: FakeOfficialAppController(),
            processScanner: FirstProducerScanner(producer: producer), producerSuspender: suspender)
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id,
                closeConflictingProcessesApproved: true, forceKillCLIApproved: true,
                approvedCLIProducers: [producer]) { _ in }
            XCTFail("Invalid account cannot complete")
        } catch SwitcherError.fileOperation(let message) {
            XCTAssertTrue(message.contains("자동 작업 재개 실패"))
            XCTAssertTrue(message.contains("인증되지 않은 상태"))
        }
        XCTAssertGreaterThanOrEqual(suspender.lease.resumeCount, 1)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
    }

    @MainActor
    func testNewCLIAfterAppQuitRelaunchesAppWithoutReplacingAuthentication() async throws {
        let fixture = try await makeCoordinatorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let app = FakeOfficialAppController()
        let coordinator = makeCoordinator(fixture: fixture,
            probe: SequenceAccountProbe(results: [fixture.identityA]), appController: app,
            processScanner: LateProcessScanner())
        var phases: [SwitchPhase] = []
        do {
            _ = try await coordinator.switchAccount(to: fixture.accountB.id) { phases.append($0) }
            XCTFail("New CLI after quit cannot be ignored")
        } catch SwitcherError.activeProcessTerminationFailed { }
        XCTAssertTrue(phases.contains(.quittingOfficialApp))
        XCTAssertFalse(phases.contains(.replacingAuthentication))
        XCTAssertEqual(app.launchCount, 1)
        XCTAssertTrue(app.isRunning(fixture.officialApp))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.authFile), fixture.authenticationA)
    }

    private func producerFixture() -> CLIProducerDescriptor {
        CLIProducerDescriptor(identity: ProcessInstanceIdentity(pid: 902, startSeconds: 100, startMicroseconds: 1),
                              executable: "/usr/local/bin/node", scriptPath: "/tmp/fixture-worker.cjs")
    }

    @MainActor
    private func makeCoordinatorFixture(rendererState: Bool = false) async throws -> CoordinatorFixture {
        let root = try TestFixtures.temporaryDirectory()
        let paths = TestFixtures.paths(root: root)
        try TestFixtures.populateSharedState(paths)
        let store = EncryptedProfileStore(paths: paths, vault: CryptoVault(keyStore: MemoryKeyStore()))
        let accountA = AccountProfile(
            displayName: "Account A",
            maskedEmail: "a***@example.com",
            planType: "pro",
            isActive: true
        )
        let accountB = AccountProfile(
            displayName: "Account B",
            maskedEmail: "b***@example.com",
            planType: "pro"
        )
        let authenticationA = rendererState ? ProjectStateFixtures.auth("a") : TestFixtures.authentication("account-a")
        let authenticationB = rendererState ? ProjectStateFixtures.auth("b") : TestFixtures.authentication("account-b")
        if rendererState { try ProjectStateFixtures.write(ProjectStateFixtures.state(existingTarget: true), paths: paths) }
        _ = try await store.save(
            profile: accountA,
            secret: ProfileSecret(authCache: authenticationA, accountEmail: "a@example.com", planType: "pro")
        )
        _ = try await store.save(
            profile: accountB,
            secret: ProfileSecret(authCache: authenticationB, accountEmail: "b@example.com", planType: "pro")
        )
        try AtomicFileWriter().write(authenticationA, to: paths.authFile)
        return CoordinatorFixture(
            root: root,
            paths: paths,
            store: store,
            accountA: accountA,
            accountB: accountB,
            authenticationA: authenticationA,
            authenticationB: authenticationB
        )
    }

    @MainActor
    private func makeCoordinator(
        fixture: CoordinatorFixture,
        probe: SequenceAccountProbe,
        appController: FakeOfficialAppController,
        processScanner: any CodexProcessScanning = StaticProcessScanner(),
        producerSuspender: any CLIProducerSuspending = RecordingProducerSuspender(),
        targetProbe: any ProfileAccountProbing = FixtureTargetProbe()
    ) -> AccountSwitchCoordinator {
        AccountSwitchCoordinator(
            paths: fixture.paths,
            officialApp: fixture.officialApp,
            profileStore: fixture.store,
            accountProbe: probe,
            targetAccountProbe: targetProbe,
            appController: appController,
            processScanner: processScanner,
            producerSuspender: producerSuspender,
            preflight: AlwaysAllowPreflight(),
            recoveryStore: RecoveryStore(
                paths: fixture.paths,
                vault: CryptoVault(keyStore: MemoryKeyStore())
            )
        )
    }
}

private struct CoordinatorFixture: Sendable {
    let root: URL
    let paths: SwitcherPaths
    let store: EncryptedProfileStore
    let accountA: AccountProfile
    let accountB: AccountProfile
    let authenticationA: Data
    let authenticationB: Data

    var identityA: AccountIdentity {
        AccountIdentity(type: "chatgpt", email: "a@example.com", planType: "pro", requiresOpenAIAuth: true)
    }

    var identityB: AccountIdentity {
        AccountIdentity(type: "chatgpt", email: "b@example.com", planType: "pro", requiresOpenAIAuth: true)
    }

    var officialApp: OfficialAppInfo {
        OfficialAppInfo(
            path: "/Applications/Codex.app",
            bundleIdentifier: "com.openai.codex",
            shortVersion: "test",
            buildVersion: "test",
            bundledCodexPath: "/Applications/Codex.app/Contents/Resources/codex"
        )
    }
}

private actor SequenceAccountProbe: AccountProbing {
    private var results: [AccountIdentity?]
    private var readCount = 0
    private var refreshRequests: [Bool] = []
    private let onRead: (@Sendable (Int) throws -> Void)?
    private let failsLimits: Bool

    init(results: [AccountIdentity?], failsLimits: Bool = false, onRead: (@Sendable (Int) throws -> Void)? = nil) {
        self.failsLimits = failsLimits
        self.results = results
        self.onRead = onRead
    }

    func readAccount(refreshToken: Bool) async throws -> AccountIdentity? {
        readCount += 1
        refreshRequests.append(refreshToken)
        try onRead?(readCount)
        guard !results.isEmpty else { return nil }
        return results.removeFirst()
    }

    func refreshTokenRequests() -> [Bool] {
        refreshRequests
    }

    func readRateLimits() async throws -> AccountRateLimits? {
        if failsLimits { throw SwitcherError.appServer("401 Unauthorized fixture") }
        return AccountRateLimits(limitID: "codex", planType: "pro", primary: RateLimitWindow(usedPercent: 28, windowDurationMinutes: 10_080, resetsAt: Date().addingTimeInterval(3600)), secondary: nil)
    }
}

private struct FixtureTargetProbe: ProfileAccountProbing {
    var error: String? = nil
    var quotaOnly = false
    var refreshed: Data? = nil

    func read(secret: ProfileSecret) async throws -> ProfileRateLimitProbeResult {
        if let error, !quotaOnly { throw SwitcherError.appServer(error) }
        return ProfileRateLimitProbeResult(
            account: AccountIdentity(type: "chatgpt", email: secret.accountEmail, planType: "pro", requiresOpenAIAuth: true),
            rateLimits: error == nil ? AccountRateLimits(limitID: "codex", planType: "pro", primary: nil, secondary: nil) : nil,
            rateLimitErrorDescription: error,
            refreshedAuthCache: refreshed ?? secret.authCache
        )
    }
}

private struct MustNotScanProcesses: CodexProcessScanning {
    func scan(officialAppPath: String?) throws -> [ProcessSummary] {
        XCTFail("Destination authentication must precede process handling")
        throw SwitcherError.fileOperation("Unexpected process scan")
    }
}

private struct StaticProcessScanner: CodexProcessScanning {
    var processes: [ProcessSummary] = []

    func scan(officialAppPath: String?) throws -> [ProcessSummary] {
        processes
    }
}

private struct AlwaysAllowPreflight: AccountSwitchPreflighting {
    func validateBeforeSwitch() async throws {}
    func validateAfterLaunch() async throws {}
}

private enum FakeCoordinatorError: Error {
    case launchFailed
}

@MainActor
private final class FakeOfficialAppController: OfficialAppControlling {
    private var running = true
    private var normalQuitResults: [Bool]
    private let failedLaunchCalls: Set<Int>
    var onQuit: (@MainActor () throws -> Void)?
    private let onLaunch: (@MainActor (Int) throws -> Void)?
    private(set) var launchCount = 0

    init(
        normalQuitResults: [Bool] = [],
        failedLaunchCalls: Set<Int> = [],
        onLaunch: (@MainActor (Int) throws -> Void)? = nil
    ) {
        self.normalQuitResults = normalQuitResults
        self.failedLaunchCalls = failedLaunchCalls
        self.onLaunch = onLaunch
    }

    func isRunning(_ app: OfficialAppInfo) -> Bool {
        running
    }

    func requestNormalQuit(_ app: OfficialAppInfo, timeout: TimeInterval) async -> Bool {
        let result = normalQuitResults.isEmpty ? true : normalQuitResults.removeFirst()
        if result {
            do { try onQuit?() } catch { XCTFail("Fixture shutdown failed: \(error)"); return false }
            running = false
        }
        return result
    }

    func forceQuit(_ app: OfficialAppInfo, userApproved: Bool) throws {
        guard userApproved else { throw SwitcherError.forceQuitApprovalRequired }
        running = false
    }

    func launch(_ app: OfficialAppInfo) async throws {
        launchCount += 1
        guard !failedLaunchCalls.contains(launchCount) else {
            running = false
            throw FakeCoordinatorError.launchFailed
        }
        try onLaunch?(launchCount)
        running = true
    }
}

private final class RespawningProcessScanner: CodexProcessScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var scans = 0
    func scan(officialAppPath: String?) throws -> [ProcessSummary] {
        lock.lock()
        defer { lock.unlock() }
        scans += 1
        guard scans > 1 else { return [] }
        return [ProcessSummary(pid: 990, parentPID: 80, executable: "/opt/homebrew/bin/codex",
                               isOfficialAppProcess: false, blocksSwitch: true)]
    }
}

private final class RecordingProducerLease: CLIProducerSuspensionLease, @unchecked Sendable {
    private(set) var resumeCount = 0
    let failsResume: Bool
    init(failsResume: Bool = false) { self.failsResume = failsResume }
    func validate() throws { }
    func resume() throws {
        resumeCount += 1
        if failsResume { throw SwitcherError.fileOperation("fixture resume failed") }
    }
}

private final class RecordingProducerSuspender: CLIProducerSuspending, @unchecked Sendable {
    let lease: RecordingProducerLease
    init(failsResume: Bool = false) { lease = RecordingProducerLease(failsResume: failsResume) }
    private(set) var suspended: [CLIProducerDescriptor] = []
    func suspend(approved: [CLIProducerDescriptor]) throws -> any CLIProducerSuspensionLease {
        suspended = approved
        return lease
    }
}

private final class FirstProducerScanner: CodexProcessScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var first = true
    private let producer: CLIProducerDescriptor
    init(producer: CLIProducerDescriptor) { self.producer = producer }
    func scan(officialAppPath: String?) throws -> [ProcessSummary] {
        lock.withLock {
            guard first else { return [] }
            first = false
            return [ProcessSummary(pid: 903, parentPID: producer.identity.pid,
                executable: "/usr/local/bin/codex", isOfficialAppProcess: false,
                blocksSwitch: true, cliProducer: producer)]
        }
    }
}

private final class LateProcessScanner: CodexProcessScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var scans = 0
    func scan(officialAppPath: String?) throws -> [ProcessSummary] {
        lock.withLock {
            scans += 1
            guard scans >= 3 else { return [] }
            return [ProcessSummary(pid: 904, parentPID: 80, executable: "/usr/local/bin/codex",
                                   isOfficialAppProcess: false, blocksSwitch: true)]
        }
    }
}
