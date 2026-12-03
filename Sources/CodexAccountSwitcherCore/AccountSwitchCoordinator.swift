import Foundation

public protocol AccountProbing: Sendable {
    func readAccount(refreshToken: Bool) async throws -> AccountIdentity?
    func readRateLimits() async throws -> AccountRateLimits?
}

extension CodexAppServerClient: AccountProbing {}

@MainActor
public final class AccountSwitchCoordinator {
    private let paths: SwitcherPaths
    private let officialApp: OfficialAppInfo
    private let profileStore: EncryptedProfileStore
    private let accountProbe: any AccountProbing
    private let targetAccountProbe: any ProfileAccountProbing
    private let appController: any OfficialAppControlling
    private let processScanner: any CodexProcessScanning
    private let processController: CodexProcessController
    private let producerSuspender: any CLIProducerSuspending
    private let preflight: any AccountSwitchPreflighting
    private let snapshotter: SessionSnapshotter
    private let recoveryStore: RecoveryStore
    private let writer: AtomicFileWriter

    public init(
        paths: SwitcherPaths,
        officialApp: OfficialAppInfo,
        profileStore: EncryptedProfileStore,
        accountProbe: any AccountProbing,
        targetAccountProbe: any ProfileAccountProbing,
        appController: any OfficialAppControlling = OfficialAppController(),
        processScanner: any CodexProcessScanning = CodexProcessScanner(),
        processController: CodexProcessController? = nil,
        producerSuspender: any CLIProducerSuspending = CLIProducerSuspender(maximumPause: 240),
        preflight: (any AccountSwitchPreflighting)? = nil,
        snapshotter: SessionSnapshotter? = nil,
        recoveryStore: RecoveryStore? = nil,
        writer: AtomicFileWriter = AtomicFileWriter()
    ) {
        self.paths = paths
        self.officialApp = officialApp
        self.profileStore = profileStore
        self.accountProbe = accountProbe
        self.targetAccountProbe = targetAccountProbe
        self.appController = appController
        self.processScanner = processScanner
        self.processController = processController ?? CodexProcessController(scanner: processScanner)
        self.producerSuspender = producerSuspender
        self.preflight = preflight ?? AccountSwitchPreflight(
            paths: paths,
            officialApp: officialApp,
            processScanner: processScanner,
            accountProbe: accountProbe
        )
        self.snapshotter = snapshotter ?? SessionSnapshotter(codexHome: paths.codexHome)
        self.recoveryStore = recoveryStore ?? RecoveryStore(paths: paths)
        self.writer = writer
    }

    public func switchAccount(
        to targetProfileID: UUID,
        forceQuitApproved: Bool = false,
        closeConflictingProcessesApproved: Bool = false,
        forceKillCLIApproved: Bool = false,
        approvedCLIProducers: [CLIProducerDescriptor] = [],
        onPhase: @escaping @MainActor (SwitchPhase) -> Void
    ) async throws -> SwitchResult {
        let switchLock = try SwitchLock.acquire(at: paths.switchLockFile)
        _ = switchLock
        var producerLease: (any CLIProducerSuspensionLease)?
        defer {
            do { try producerLease?.resume() }
            catch { SecureLogger.error("자동 작업 재개 확인 실패: \(Redactor.redact(error.localizedDescription))") }
        }
        var officialAppWasQuit = false
        var authenticationChanged = false
        var previousAuthentication: Data?
        var previousIdentity: AccountIdentity?
        var previousActiveProfileID: UUID?
        let projectState = LocalProjectStateTransfer(paths: paths)
        var projectPlan: LocalProjectStateTransfer.Plan?
        var projectStateWriteAttempted = false

        do {
            // Authenticate the destination before pausing producers, closing CLI
            // work, quitting the desktop, or touching the shared auth file.
            onPhase(.checkingTargetAccount)
            var targetSecret = try await profileStore.secret(for: targetProfileID)
            try AuthCacheValidator.validate(targetSecret.authCache)
            let duplicates = try await profileStore.duplicateIdentityGroups()
            guard !duplicates.contains(where: { $0.contains(where: { $0.id == targetProfileID }) }) else {
                throw SwitcherError.accountVerificationFailed("선택한 프로필이 다른 프로필과 같은 계정에 연결되어 있습니다. 원래 계정으로 재연결해야 합니다")
            }
            do {
                let target = try await targetAccountProbe.read(secret: targetSecret)
                // Persist any rotated credential even if the optional quota call
                // failed. The store independently enforces the same identity.
                try await profileStore.updateCachedAuthentication(
                    profileID: targetProfileID, authCache: target.refreshedAuthCache, identity: target.account
                )
                // account/read alone may only read a cached identity; require a
                // successful authenticated server call before disrupting work.
                guard target.rateLimits != nil else {
                    throw SwitcherError.appServer(target.rateLimitErrorDescription ?? "전환할 계정의 서버 인증을 확인하지 못했습니다")
                }
            } catch SwitcherError.appServer(let message) where SwitcherError.isAuthenticationRejection(message) {
                throw SwitcherError.targetAuthenticationRejected
            }

            onPhase(.checkingProcesses)
            let processes = try processScanner.scan(officialAppPath: officialApp.path)
            let blockers = processes.filter(\.blocksSwitch).map(\.safeDescription)
            let producers = Array(Set(processes.filter(\.blocksSwitch).compactMap(\.cliProducer)))
            guard producers.allSatisfy({ approvedCLIProducers.contains($0) }) else {
                throw SwitcherError.producerPauseApprovalRequired(producers, blockers)
            }
            if !approvedCLIProducers.isEmpty {
                // Include approved workers between calls, even if their CLI just exited.
                // The watchdog revalidates each exact process birth/script before STOP.
                producerLease = try producerSuspender.suspend(approved: Array(Set(approvedCLIProducers)))
            }
            if !blockers.isEmpty {
                guard closeConflictingProcessesApproved else {
                    throw SwitcherError.activeProcessConflict(blockers)
                }
                onPhase(.closingConflictingProcesses)
                try await processController.closeConflictingProcesses(
                    officialAppPath: officialApp.path, forceKillApproved: forceKillCLIApproved
                )
                let remaining = try processScanner.scan(officialAppPath: officialApp.path)
                    .filter(\.blocksSwitch)
                    .map(\.safeDescription)
                guard remaining.isEmpty else {
                    throw SwitcherError.activeProcessTerminationFailed(remaining)
                }
            }

            onPhase(.checkingAuthenticationSource)
            try await preflight.validateBeforeSwitch()

            onPhase(.snapshottingSessions)
            let snapshotter = self.snapshotter
            let before = try await Task.detached {
                try snapshotter.capture(mode: .metadataOnly)
            }.value
            onPhase(.savingCurrentAccount)
            previousIdentity = try await accountProbe.readAccount(refreshToken: false)
            // A last-switch record may be stale after manual desktop login.
            // Ambiguous duplicate profiles must not be overwritten automatically.
            if let email = previousIdentity?.email {
                previousActiveProfileID = try? await profileStore.profile(matchingAccountEmail: email)?.id
            }
            if FileManager.default.fileExists(atPath: paths.authFile.path) {
                let currentAuthentication = try Data(contentsOf: paths.authFile, options: .mappedIfSafe)
                try AuthCacheValidator.validate(currentAuthentication)
                previousAuthentication = currentAuthentication
                if let previousActiveProfileID, let previousIdentity {
                    try await profileStore.updateCachedAuthentication(
                        profileID: previousActiveProfileID,
                        authCache: currentAuthentication,
                        identity: previousIdentity
                    )
                }
            }
            guard let previousAuthentication else {
                throw SwitcherError.invalidAuthenticationCache
            }
            // Saving the current account may rotate this target's token.
            targetSecret = try await profileStore.secret(for: targetProfileID)

            // Detect unsupported account/sidebar state before disrupting the desktop.
            // Prepare again after shutdown to include its final persisted changes.
            _ = try projectState.prepare(sourceAuthentication: previousAuthentication,
                                         targetAuthentication: targetSecret.authCache)

            // A background producer may have
            // started another CLI since the initial check; do not quit the app
            // or replace credentials underneath that new work.
            let newBlockers = try processScanner.scan(officialAppPath: officialApp.path)
                .filter(\.blocksSwitch).map(\.safeDescription)
            guard newBlockers.isEmpty else {
                throw SwitcherError.activeProcessTerminationFailed(newBlockers)
            }

            try producerLease?.validate()
            onPhase(.quittingOfficialApp)
            let didQuit = await appController.requestNormalQuit(officialApp, timeout: 15)
            if !didQuit {
                guard forceQuitApproved else { throw SwitcherError.forceQuitApprovalRequired }
                try appController.forceQuit(officialApp, userApproved: true)
                try? await Task.sleep(for: .seconds(1))
                guard !appController.isRunning(officialApp) else {
                    throw SwitcherError.officialAppQuitTimedOut
                }
            }

            officialAppWasQuit = true
            guard !appController.isRunning(officialApp) else {
                throw SwitcherError.officialAppQuitTimedOut
            }
            try producerLease?.validate()
            let lateBlockers = try processScanner.scan(officialAppPath: officialApp.path)
                .filter(\.blocksSwitch).map(\.safeDescription)
            guard lateBlockers.isEmpty else {
                throw SwitcherError.activeProcessTerminationFailed(lateBlockers)
            }

            onPhase(.backingUpAuthentication)
            try recoveryStore.createBackup(from: previousAuthentication)
            let quiescentBefore = try await Task.detached {
                try snapshotter.capture(mode: .metadataOnly)
            }.value
            try producerLease?.validate()

            onPhase(.replacingAuthentication)
            // write may throw after its atomic rename; rollback every attempted mutation.
            authenticationChanged = true
            try writer.write(targetSecret.authCache, to: paths.authFile)
            guard try writer.permissions(of: paths.authFile) == 0o600 else {
                throw SwitcherError.fileOperation("활성 인증 파일 권한이 0600이 아닙니다")
            }

            onPhase(.validatingAccount)
            // The encrypted profile already preserves the latest auth.json emitted by
            // its isolated App Server probe. Forcing another refresh here can invalidate
            // a rotating refresh token between the isolated and shared homes, making a
            // usable profile look logged out immediately after replacement.
            guard let targetIdentity = try await accountProbe.readAccount(refreshToken: false) else {
                throw SwitcherError.accountVerificationFailed("account/read가 인증되지 않은 상태를 반환했습니다")
            }
            try verify(identity: targetIdentity, matches: targetSecret)
            try await profileStore.markActive(targetProfileID, identity: targetIdentity)

            onPhase(.verifyingAuthenticationIsolation)
            let quiescentAfter = try await Task.detached {
                try snapshotter.capture(mode: .metadataOnly)
            }.value
            let isolationComparison = snapshotter.compare(quiescentBefore, quiescentAfter)
            guard isolationComparison.isUnchanged else {
                let changedPaths = (
                    isolationComparison.deleted
                        + isolationComparison.modified
                        + isolationComparison.added
                ).sorted()
                throw SwitcherError.protectedStateChangedDuringSwitch(changedPaths)
            }

            onPhase(.preservingProjectState)
            projectPlan = try projectState.prepare(sourceAuthentication: previousAuthentication,
                                                   targetAuthentication: targetSecret.authCache)
            if let projectPlan {
                projectStateWriteAttempted = true
                try projectState.apply(projectPlan) {
                    guard !self.appController.isRunning(self.officialApp) else {
                        throw SwitcherError.officialAppQuitTimedOut
                    }
                }
                let staged = try await Task.detached { try snapshotter.capture(mode: .metadataOnly) }.value
                let changes = snapshotter.compare(quiescentAfter, staged)
                guard changes.deleted.isEmpty, changes.added.isEmpty,
                      changes.modified.allSatisfy({ $0 == ".codex-global-state.json" }) else {
                    throw SwitcherError.protectedStateChangedDuringSwitch(changes.deleted + changes.added + changes.modified)
                }
            }

            onPhase(.relaunchingOfficialApp)
            try await appController.launch(officialApp)
            try? await Task.sleep(for: .seconds(1))
            guard appController.isRunning(officialApp) else {
                throw SwitcherError.fileOperation("공식 앱 재실행을 확인하지 못했습니다")
            }
            try await preflight.validateAfterLaunch()

            onPhase(.verifyingSessionProtection)
            let after = try await Task.detached {
                try snapshotter.capture(mode: .metadataOnly)
            }.value
            let comparison = snapshotter.compare(before, after)
            if comparison.hasDestructiveChange {
                throw SwitcherError.sessionFilesMissing(comparison.deleted)
            }

            guard let confirmed = try await accountProbe.readAccount(refreshToken: false) else {
                throw SwitcherError.accountVerificationFailed("재실행 후 저장 인증 계정을 확인하지 못했습니다")
            }
            try verify(identity: confirmed, matches: targetSecret)
            let confirmedCache = try Data(contentsOf: paths.authFile)
            guard ProfileIdentity.matches(targetSecret, ProfileSecret(
                authCache: confirmedCache, accountEmail: confirmed.email, planType: confirmed.planType
            )) else {
                throw SwitcherError.accountVerificationFailed("재실행 후 인증 계정이 대상 프로필과 다릅니다")
            }
            guard let limits = try await accountProbe.readRateLimits() else {
                throw SwitcherError.accountVerificationFailed("전환 대상 계정의 서버 한도를 확인하지 못했습니다")
            }
            if let projectPlan {
                onPhase(.verifyingProjectState)
                let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while true {
                    do { try projectState.verify(projectPlan); break }
                    catch {
                        guard ContinuousClock.now < deadline else { throw error }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                }
            }
            try producerLease?.validate()
            try producerLease?.resume()
            producerLease = nil
            onPhase(.completed)
            return SwitchResult(account: confirmed, snapshotChanges: comparison, rateLimits: limits)
        } catch {
            let originalError = error
            var failure: Error = originalError
            do {
                if authenticationChanged, let previousAuthentication {
                    onPhase(.rollingBack)
                    guard await appController.requestNormalQuit(officialApp, timeout: 5) else {
                        throw SwitcherError.officialAppQuitTimedOut
                    }
                    guard !appController.isRunning(officialApp) else {
                        throw SwitcherError.officialAppQuitTimedOut
                    }
                    var projectRollbackError: Error?
                    if projectStateWriteAttempted, let projectPlan {
                        do {
                            try projectState.rollback(projectPlan) {
                                guard !self.appController.isRunning(self.officialApp) else {
                                    throw SwitcherError.officialAppQuitTimedOut
                                }
                            }
                        } catch {
                            // A settings I/O error must not prevent restoration of
                            // the previous credentials. Its original owner slot is
                            // still intact and a private file backup is available.
                            projectRollbackError = error
                        }
                    }
                    try writer.write(previousAuthentication, to: paths.authFile)
                    guard try writer.permissions(of: paths.authFile) == 0o600 else {
                        throw SwitcherError.fileOperation("롤백된 인증 파일 권한이 0600이 아닙니다")
                    }
                    if let previousActiveProfileID, let previousIdentity {
                        try await profileStore.markActive(previousActiveProfileID, identity: previousIdentity)
                    } else {
                        try await profileStore.clearActiveProfile()
                    }
                    try await appController.launch(officialApp)
                    guard appController.isRunning(officialApp) else {
                        throw SwitcherError.fileOperation("롤백 후 공식 앱 재실행을 확인하지 못했습니다")
                    }
                    if previousIdentity != nil {
                        guard let restored = try await accountProbe.readAccount(refreshToken: false) else {
                            throw SwitcherError.accountVerificationFailed("롤백 후 계정이 인증되지 않았습니다")
                        }
                        if let expectedEmail = previousIdentity?.email, let actualEmail = restored.email,
                           expectedEmail.caseInsensitiveCompare(actualEmail) != .orderedSame {
                            throw SwitcherError.accountMismatch(
                                expected: Redactor.maskEmail(expectedEmail) ?? "unknown",
                                actual: Redactor.maskEmail(actualEmail) ?? "unknown"
                            )
                        }
                    }
                    if let projectRollbackError { throw projectRollbackError }
                } else if officialAppWasQuit {
                    try await appController.launch(officialApp)
                }
            } catch let rollbackError {
                failure = SwitcherError.rollbackFailed(Redactor.redact(rollbackError.localizedDescription))
            }
            do {
                try producerLease?.resume()
                producerLease = nil
            } catch let resumeError {
                throw SwitcherError.fileOperation(
                    "\(Redactor.redact(failure.localizedDescription)) · 자동 작업 재개 실패: \(Redactor.redact(resumeError.localizedDescription))"
                )
            }
            throw failure
        }
    }

    public func emergencyRestore() async throws {
        guard await appController.requestNormalQuit(officialApp, timeout: 10) else {
            throw SwitcherError.officialAppQuitTimedOut
        }
        try recoveryStore.restoreLatest()
        try await appController.launch(officialApp)
        guard appController.isRunning(officialApp) else {
            throw SwitcherError.fileOperation("긴급 복구 후 공식 앱 재실행을 확인하지 못했습니다")
        }
        guard try await accountProbe.readAccount(refreshToken: false) != nil else {
            throw SwitcherError.accountVerificationFailed("긴급 복구 후 계정을 확인하지 못했습니다")
        }
    }

    private func verify(identity: AccountIdentity, matches secret: ProfileSecret) throws {
        guard identity.type == "chatgpt" else {
            throw SwitcherError.accountVerificationFailed("ChatGPT 관리형 인증이 아닙니다")
        }
        if let expected = secret.accountEmail, let actual = identity.email,
           expected.caseInsensitiveCompare(actual) != .orderedSame {
            throw SwitcherError.accountMismatch(
                expected: Redactor.maskEmail(expected) ?? "unknown",
                actual: Redactor.maskEmail(actual) ?? "unknown"
            )
        }
        if secret.accountEmail != nil, identity.email == nil {
            throw SwitcherError.accountVerificationFailed("계정 이메일을 검증할 수 없습니다")
        }
    }
}
