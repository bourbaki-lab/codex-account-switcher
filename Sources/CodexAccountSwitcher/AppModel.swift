import AppKit
import CodexAccountSwitcherCore
import Foundation
import ServiceManagement

enum AccountDisplayMode: Equatable {
    case checking
    case officialHostManaged
    case storedAuthentication
    case switchVerified
}

struct ProfileRateLimitStatus: Equatable, Sendable {
    var account: AccountIdentity
    var rateLimits: AccountRateLimits
    var checkedAt: Date
}

@MainActor
final class AppModel: ObservableObject {
    @Published var environment: EnvironmentReport?
    @Published var profiles: [AccountProfile] = []
    @Published var currentAccount: AccountIdentity?
    @Published var storedAccount: AccountIdentity?
    @Published var accountDisplayMode: AccountDisplayMode = .checking
    @Published var rateLimits: AccountRateLimits?
    @Published var rateLimitFailure: String?
    @Published var rateLimitProfileID: UUID?
    @Published var profileRateLimits: [UUID: ProfileRateLimitStatus] = [:]
    @Published var profileRateLimitFailures: [UUID: String] = [:]
    @Published var profileIdentityWarnings: [UUID: String] = [:]
    @Published var lastRateLimitRefreshAt: Date?
    @Published var isRefreshingRateLimits = false
    @Published var usage: AccountUsageSummary?
    @Published var phase: SwitchPhase = .idle
    @Published var statusMessage = "환경 확인 대기 중"
    @Published var isBusy = false
    @Published var routingThreadID = ""
    @Published var routingState = AccountRoutingState()
    @Published var routingSessions: [AccountRoutingSession] = []
    @Published private(set) var relayServiceReady = false
    @Published private(set) var relayServiceError: String?
    @Published var continuityRecord: ContinuityTestRecord?
    @Published var lastSnapshotComparison: SnapshotComparison?
    @Published var oneClickSwitchAvailability = OneClickSwitchAvailability.unavailable("환경 확인 중")

    let paths = SwitcherPaths()
    let profileStore: EncryptedProfileStore
    let profileCredentialCoordinator: ProfileCredentialCoordinator
    let continuityStore: ContinuityTestStore
    private var didBootstrap = false

    init() {
        let store = EncryptedProfileStore(paths: paths)
        profileStore = store
        profileCredentialCoordinator = ProfileCredentialCoordinator(paths: paths, store: store)
        continuityStore = ContinuityTestStore(paths: paths)
    }

    func relayServiceDidStart() {
        relayServiceReady = true
        relayServiceError = nil
    }

    func relayServiceDidFail(_ error: Error) {
        relayServiceReady = false
        relayServiceError = "계정 중계 시작 실패: \(Redactor.redact(error.localizedDescription))"
    }

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        await refreshAll()
    }

    func refreshAll() async {
        isBusy = true
        phase = .idle
        accountDisplayMode = .checking
        currentAccount = nil
        storedAccount = nil
        rateLimits = nil
        rateLimitFailure = nil
        rateLimitProfileID = nil
        profileRateLimits = [:]
        profileRateLimitFailures = [:]
        profileIdentityWarnings = [:]
        lastRateLimitRefreshAt = nil
        usage = nil
        oneClickSwitchAvailability = .unavailable("환경 확인 중")
        statusMessage = "현재 환경 확인 중"
        let report = EnvironmentInspector(paths: paths).inspect()
        environment = report
        do {
            profiles = try await profileStore.loadProfiles()
            continuityRecord = try await continuityStore.load()
            if report.officialAppAuthenticationMode == .hostManaged {
                accountDisplayMode = .officialHostManaged
                statusMessage = "공식 앱은 호스트 관리 인증을 사용 중입니다. auth.json 계정 한도를 확인합니다"
                SecureLogger.info("공식 앱 호스트 관리 인증 감지: auth.json 계정을 현재 계정으로 표시하지 않음")
            } else if report.authFileExists {
                let result = try await readAuthenticationFileUsage()
                let identity = result.account
                storedAccount = identity
                currentAccount = identity
                rateLimits = result.rateLimits
                rateLimitFailure = rateLimits == nil
                    ? rateLimitUnavailableMessage(for: identity, requestFailed: result.rateLimitErrorDescription != nil)
                    : nil
                // The read-only usage endpoint does not provide lifetime usage.
                usage = nil
                accountDisplayMode = .storedAuthentication
                try await reconcileActiveProfile(using: identity)
                statusMessage = "저장된 인증 계정을 확인했습니다"
                if let storedAccount {
                    SecureLogger.info(
                        "저장 인증 읽기 전용 확인 성공 email=\(Redactor.maskEmail(storedAccount.email) ?? "none") plan=\(storedAccount.planType ?? "unknown")"
                    )
                }
                if let primary = rateLimits?.primary {
                    SecureLogger.info("저장 인증 한도 조회 성공 usedPercent=\(Int(primary.usedPercent))")
                }
            } else {
                accountDisplayMode = .storedAuthentication
                statusMessage = "로그인이 필요합니다"
            }
            if let binary = binaryURL(from: report) {
                await refreshProfileRateLimits(binaryURL: binary)
                if report.officialAppAuthenticationMode == .hostManaged {
                    await refreshHostManagedRateLimitReference(using: report)
                    statusMessage = rateLimits == nil && profileRateLimits.isEmpty
                        ? "공식 앱 현재 계정과 사용량은 공식 앱에서 확인하세요"
                        : "공식 앱 현재 계정은 앱에서 확인하세요. auth.json 및 저장 프로필 한도를 새로고침했습니다"
                }
                lastRateLimitRefreshAt = Date()
            }
        } catch {
            accountDisplayMode = report.officialAppAuthenticationMode == .hostManaged
                ? .officialHostManaged
                : .storedAuthentication
            statusMessage = Redactor.redact(error.localizedDescription)
            SecureLogger.error(statusMessage)
        }
        oneClickSwitchAvailability = AccountSwitchPreflightPolicy.evaluate(
            credentialsStoreSetting: report.credentialsStoreSetting,
            authFileExists: report.authFileExists,
            officialAppAuthenticationMode: report.officialAppAuthenticationMode,
            runtimeIdentityAvailable: storedAccount != nil
        )
        isBusy = false
    }

    /// Keeps the visible quota values fresh without repeating the heavier
    /// environment inspection. SwiftUI cancels this task when the popover
    /// content disappears, and starts it again on the next open.
    func editNickname(_ profile: AccountProfile) {
        guard let nickname = NicknamePrompt.ask(
            title: "Codex 프로필 별명",
            detail: "\(profile.maskedEmail ?? "이메일 없음")\(profile.planType.map { " · \($0.capitalized)" } ?? "")",
            current: profile.displayName
        ), !nickname.isEmpty, nickname != profile.displayName else { return }
        Task {
            do {
                try await profileStore.rename(profile.id, to: nickname)
                profiles = try await profileStore.loadProfiles()
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
        }
    }

    func runAutomaticRateLimitRefresh() async {
        await bootstrap()
        await refreshRateLimits()

        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
            await refreshRateLimits()
        }
    }

    func refreshRateLimits() async {
        guard
            !isBusy,
            !isRefreshingRateLimits,
            let report = environment,
            let binary = binaryURL(from: report)
        else { return }

        isRefreshingRateLimits = true
        defer { isRefreshingRateLimits = false }

        await refreshProfileRateLimits(binaryURL: binary)
        if report.officialAppAuthenticationMode == .hostManaged {
            await refreshHostManagedRateLimitReference(using: report)
        } else {
            await refreshStoredAuthenticationRateLimitReference(using: report)
        }
        lastRateLimitRefreshAt = Date()
        SecureLogger.info("Codex 한도 자동 새로고침 완료")
    }

    func captureCurrentAccount() {
        Task {
            guard let identity = storedAccount else {
                statusMessage = "먼저 저장된 인증을 새로고침하세요"
                return
            }
            isBusy = true
            do {
                let matchingProfile: AccountProfile?
                do {
                    let lock = try await SwitchLock.acquireWaiting(at: paths.switchLockFile)
                    defer { withExtendedLifetime(lock) {} }
                    let data = try Data(contentsOf: paths.authFile, options: .mappedIfSafe)
                    try AuthCacheValidator.validate(data)
                    if let email = identity.email {
                        matchingProfile = try await profileStore.profile(matchingAccountEmail: email)
                    } else {
                        matchingProfile = nil
                    }
                    let profile = AccountProfile(
                        id: matchingProfile?.id ?? UUID(),
                        displayName: matchingProfile?.displayName
                            ?? "\((identity.planType ?? "ChatGPT").capitalized) Account \(profiles.count + 1)",
                        maskedEmail: Redactor.maskEmail(identity.email),
                        planType: identity.planType,
                        createdAt: matchingProfile?.createdAt ?? Date(),
                        lastValidatedAt: Date(),
                        isActive: true
                    )
                    _ = try await profileStore.save(
                        profile: profile,
                        secret: ProfileSecret(authCache: data, accountEmail: identity.email, planType: identity.planType)
                    )
                    try await profileStore.markActive(profile.id, identity: identity)
                }
                profiles = try await profileStore.loadProfiles()
                if let report = environment, let binary = binaryURL(from: report) {
                    await refreshProfileRateLimits(binaryURL: binary)
                    if report.officialAppAuthenticationMode == .hostManaged {
                        await refreshHostManagedRateLimitReference(using: report)
                    }
                }
                statusMessage = matchingProfile == nil
                    ? "auth.json의 저장 계정을 암호화해 등록했습니다"
                    : "auth.json에 저장된 인증을 갱신했습니다"
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
            isBusy = false
        }
    }

    func addAccount(flow: LoginFlow = .browser, replacing profile: AccountProfile? = nil, preservingIdentity: Bool = false) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            // A background quota probe can rotate saved credentials. Finish it
            // before starting a login that replaces those credentials.
            while isRefreshingRateLimits && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            defer { isBusy = false }
            guard let report = environment, let binary = binaryURL(from: report) else {
                statusMessage = "Codex App Server 실행 파일을 찾지 못했습니다"
                return
            }
            statusMessage = preservingIdentity ? "\(profile?.displayName ?? "선택한 계정") 재로그인 준비 중" : (profile == nil ? "공식 ChatGPT 로그인 준비 중" : "교체할 계정 로그인 준비 중")
            do {
                let registration = AccountRegistrationService(binaryURL: binary, profileStore: profileStore, paths: paths)
                let registeredProfile = try await registration.register(flow: flow, replacing: profile, preservingIdentity: preservingIdentity) { challenge in
                    await MainActor.run {
                        if let code = challenge.userCode {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(code, forType: .string)
                        }
                        return NSWorkspace.shared.open(challenge.verificationURL)
                    }
                }
                profiles = try await profileStore.loadProfiles()
                if let currentAccount, accountDisplayMode != .officialHostManaged {
                    try await reconcileActiveProfile(using: currentAccount)
                }
                if let profile {
                    let remainsActive = profiles.first(where: { $0.id == registeredProfile.id })?.isActive == true
                    statusMessage = preservingIdentity
                        ? "\(profile.displayName) 재로그인을 완료했습니다. 전환을 눌러 적용하세요"
                        : remainsActive
                        ? "\(profile.displayName)의 저장된 인증을 갱신했습니다"
                        : "\(profile.displayName)의 저장 계정을 변경했습니다. 적용하려면 전환을 누르세요"
                } else {
                    statusMessage = flow == .browser
                        ? "계정을 암호화해 등록하거나 기존 인증을 갱신했습니다"
                        : "계정을 등록하거나 갱신했습니다. Device Code는 클립보드에 복사했습니다"
                }
                await refreshProfileRateLimits(binaryURL: binary)
                if report.officialAppAuthenticationMode == .hostManaged {
                    await refreshHostManagedRateLimitReference(using: report)
                }
                SecureLogger.info(profile == nil ? "공식 로그인 프로필 등록 성공" : "공식 로그인 프로필 교체 성공")
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
                SecureLogger.error(statusMessage)
            }
        }
    }

    func reauthenticate(_ profile: AccountProfile, flow: LoginFlow = .browser) {
        addAccount(flow: flow, replacing: profile, preservingIdentity: true)
    }

    func refreshRoutingStatus() {
        let store = AccountRoutingStore(paths: paths)
        if let state = try? store.read() { routingState = state }
        if let sessions = try? store.recentSessions() { routingSessions = sessions }
        if routingThreadID.isEmpty {
            routingThreadID = routingState.threads.keys.sorted().first ?? routingSessions.first?.threadID ?? ""
        }
    }

    func selectRoutingAccount(_ profile: AccountProfile) {
        guard !isBusy, UUID(uuidString: routingThreadID) != nil else { return }
        guard relayServiceReady else {
            statusMessage = relayServiceError ?? "계정 중계 서비스를 시작하는 중입니다"
            return
        }
        let thread = routingThreadID
        isBusy = true
        Task {
            defer { isBusy = false }
            while isRefreshingRateLimits && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            do {
                guard let report = environment, let binary = binaryURL(from: report) else {
                    throw SwitcherError.officialAppNotFound
                }
                try await profileCredentialCoordinator.select(profileID: profile.id, threadID: thread, binaryURL: binary)
                refreshRoutingStatus()
                statusMessage = "선택한 기존 대화의 다음 요청부터 \(profile.displayName) 사용 · 앱 재시작 없음"
            } catch { statusMessage = Redactor.redact(error.localizedDescription) }
        }
    }

    func clearRoutingAccount() {
        do {
            try AccountRoutingStore(paths: paths).select(profileID: nil, threadID: routingThreadID)
            refreshRoutingStatus()
            statusMessage = "다음 요청부터 공식 앱 로그인 계정 사용"
        } catch { statusMessage = Redactor.redact(error.localizedDescription) }
    }

    func requestAccountChange(_ profile: AccountProfile, flow: LoginFlow) {
        let alert = NSAlert()
        alert.messageText = "\(profile.displayName)의 저장 계정을 변경할까요?"
        alert.informativeText = "공식 로그인으로 새 인증을 받은 뒤 이 프로필의 암호화된 인증만 교체합니다. 현재 사용 중인 계정은 즉시 바뀌지 않으며, 완료 후 전환 버튼을 눌러 적용합니다."
        alert.addButton(withTitle: "계정 변경")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        addAccount(flow: flow, replacing: profile)
    }

    func requestSwitch(to profile: AccountProfile) {
        guard !isBusy else {
            statusMessage = "다른 작업이 끝난 뒤 다시 전환하세요"
            return
        }
        guard oneClickSwitchAvailability.isAvailable else {
            statusMessage = SwitcherError.oneClickSwitchUnavailable(
                oneClickSwitchAvailability.reason ?? "인증 저장 방식을 확인할 수 없습니다."
            ).localizedDescription
            return
        }
        let alert = NSAlert()
        alert.messageText = "\(profile.displayName) 계정으로 전환할까요?"
        var explanation = "공식 ChatGPT/Codex 앱을 정상 종료한 뒤 인증 캐시만 교체하고 다시 실행합니다. 별도 Codex CLI가 열려 있으면 종료 승인을 한 번 더 요청합니다."
        if let warning = oneClickSwitchAvailability.warning {
            explanation += "\n\n주의: \(warning)"
        }
        alert.informativeText = explanation
        alert.addButton(withTitle: "전환")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        performSwitch(to: profile, forceQuitApproved: false, closeConflictingProcessesApproved: false)
    }

    func openOfficialApp() {
        Task {
            guard let app = environment?.officialApp else {
                statusMessage = SwitcherError.officialAppNotFound.localizedDescription
                return
            }
            do {
                try await OfficialAppController().open(app)
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
        }
    }

    func guidedSwitch(to targetProfile: AccountProfile? = nil) {
        let alert = NSAlert()
        alert.messageText = targetProfile.map { "\($0.displayName) 계정으로 공식 로그인할까요?" }
            ?? "공식 로그인으로 계정을 바꿀까요?"
        let targetHint = targetProfile?.maskedEmail.map { " 대상 계정: \($0)." } ?? ""
        alert.informativeText = "공식 앱의 로그아웃 메뉴를 실행한 뒤 로그인 화면을 엽니다.\(targetHint) 원하는 계정의 로그인은 공식 앱에서 직접 완료해야 하며 로컬 task와 프로젝트 파일은 삭제하지 않습니다."
        alert.addButton(withTitle: "로그아웃 후 로그인")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            guard let report = environment, let app = report.officialApp else {
                statusMessage = "공식 앱을 찾지 못했습니다"
                return
            }
            isBusy = true
            var madeBackup = false
            do {
                if report.officialAppAuthenticationMode == .hostManaged {
                    let appController = OfficialAppController()
                    try await appController.open(app)
                    try await OfficialAppAccountController().requestLogout(app)
                    currentAccount = nil
                    storedAccount = nil
                    rateLimits = nil
                    rateLimitFailure = nil
                    rateLimitProfileID = nil
                    usage = nil
                    accountDisplayMode = .officialHostManaged
                    statusMessage = targetProfile.map {
                        "공식 앱에서 \($0.maskedEmail ?? $0.displayName) 계정으로 로그인하세요"
                    } ?? "공식 앱에서 원하는 계정으로 로그인하세요"
                    SecureLogger.info("공식 앱 로그아웃 메뉴 실행 완료")
                    isBusy = false
                    return
                }
                guard let client = appServerClient(from: report) else {
                    throw SwitcherError.appServer("Codex App Server 실행 파일을 찾지 못했습니다")
                }
                let blockers = try CodexProcessScanner().scan(officialAppPath: app.path)
                    .filter(\.blocksSwitch)
                    .map(\.safeDescription)
                guard blockers.isEmpty else { throw SwitcherError.activeProcessConflict(blockers) }
                if FileManager.default.fileExists(atPath: paths.authFile.path) {
                    let auth = try Data(contentsOf: paths.authFile, options: .mappedIfSafe)
                    try RecoveryStore(paths: paths).createBackup(from: auth)
                    madeBackup = true
                }
                let controller = OfficialAppController()
                guard await controller.requestNormalQuit(app) else {
                    throw SwitcherError.officialAppQuitTimedOut
                }
                try await client.logout()
                try await controller.launch(app)
                currentAccount = nil
                storedAccount = nil
                accountDisplayMode = .officialHostManaged
                rateLimits = nil
                rateLimitFailure = nil
                rateLimitProfileID = nil
                statusMessage = "공식 앱에서 원하는 계정으로 직접 로그인한 뒤 새로고침하세요"
            } catch {
                if madeBackup {
                    try? RecoveryStore(paths: paths).restoreLatest()
                    try? await OfficialAppController().launch(app)
                }
                statusMessage = Redactor.redact(error.localizedDescription)
            }
            isBusy = false
        }
    }

    func emergencyRestore() {
        let alert = NSAlert()
        alert.messageText = "마지막 인증 백업을 복원할까요?"
        alert.informativeText = "공식 앱을 종료하고 암호화된 긴급복구 백업을 되돌린 뒤 앱을 다시 실행합니다."
        alert.addButton(withTitle: "복원")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            guard
                let report = environment,
                let app = report.officialApp,
                let client = appServerClient(from: report)
            else {
                statusMessage = "복구에 필요한 공식 앱 정보를 찾지 못했습니다"
                return
            }
            isBusy = true
            do {
                let coordinator = AccountSwitchCoordinator(
                    paths: paths,
                    officialApp: app,
                    profileStore: profileStore,
                    accountProbe: client,
                    targetAccountProbe: ProfileRateLimitProbe(binaryURL: client.binaryURL)
                )
                try await coordinator.emergencyRestore()
                statusMessage = "마지막 인증 백업을 복원했습니다"
                await refreshAll()
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
            isBusy = false
        }
    }

    func beginContinuityTest() {
        Task {
            do {
                let activeID = profiles.first(where: \.isActive)?.id
                let record = try await continuityStore.begin(
                    sourceProfileID: activeID,
                    sourceAccount: currentAccount?.email
                )
                continuityRecord = record
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.marker, forType: .string)
                statusMessage = "마커를 복사했습니다. 공식 앱의 테스트 대화에 붙여넣은 뒤 '마커 찾기'를 누르세요"
                openOfficialApp()
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
        }
    }

    func locateContinuityMarker() {
        Task {
            guard let record = continuityRecord else { return }
            isBusy = true
            do {
                guard let match = try SessionMarkerFinder(codexHome: paths.codexHome).find(marker: record.marker) else {
                    throw SwitcherError.markerNotFound
                }
                continuityRecord = try await continuityStore.recordMarkerMatch(match)
                statusMessage = "기존 세션을 찾았습니다. 대상 계정으로 전환하고 같은 대화에서 후속 질문을 실행하세요"
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
            isBusy = false
        }
    }

    func finishContinuityTest(_ verdict: ContinuityVerdict) {
        Task {
            do {
                continuityRecord = try await continuityStore.finish(
                    verdict: verdict,
                    targetProfileID: profiles.first(where: \.isActive)?.id,
                    targetAccount: currentAccount?.email,
                    followUpSucceeded: verdict == .pass,
                    notes: verdict == .pass ? "동일 세션에서 실제 후속 요청 성공을 사용자가 확인함" : nil
                )
                statusMessage = "Session Continuity 판정을 \(verdict.rawValue)로 기록했습니다"
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
        }
    }

    func openBundledDocument(_ name: String) {
        let candidates = [
            Bundle.main.resourceURL?.appending(path: "Documentation/\(name)"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: "docs/\(name)")
        ].compactMap { $0 }
        guard let file = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            statusMessage = "문서를 찾지 못했습니다: \(name)"
            return
        }
        NSWorkspace.shared.open(file)
    }

    func deleteProfile(_ profile: AccountProfile) {
        guard !isBusy, !isRefreshingRateLimits else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                // Re-check the routing file under the coordinator's locks. A
                // socket selection may have changed it since the menu opened.
                try await profileCredentialCoordinator.delete(profileID: profile.id)
                profiles = try await profileStore.loadProfiles()
                refreshRoutingStatus()
                profileRateLimits[profile.id] = nil
                profileRateLimitFailures[profile.id] = nil
                if rateLimitProfileID == profile.id {
                    rateLimitProfileID = nil
                    rateLimits = nil
                    rateLimitFailure = nil
                }
                statusMessage = "프로필을 삭제했습니다"
            } catch {
                statusMessage = Redactor.redact(error.localizedDescription)
            }
        }
    }

    private func performSwitch(
        to profile: AccountProfile,
        forceQuitApproved: Bool,
        closeConflictingProcessesApproved: Bool,
        forceKillCLIApproved: Bool = false,
        approvedCLIProducers: [CLIProducerDescriptor] = []
    ) {
        guard !isBusy else {
            statusMessage = "다른 작업이 끝난 뒤 다시 전환하세요"
            return
        }
        isBusy = true
        Task {
            if isRefreshingRateLimits {
                statusMessage = "한도 갱신 완료 후 계정 전환을 시작합니다"
            }
            while isRefreshingRateLimits && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard
                let report = environment,
                let app = report.officialApp,
                let client = appServerClient(from: report)
            else {
                statusMessage = "공식 앱 또는 App Server를 찾지 못했습니다"
                isBusy = false
                return
            }
            do {
                let coordinator = AccountSwitchCoordinator(
                    paths: paths,
                    officialApp: app,
                    profileStore: profileStore,
                    accountProbe: client,
                    targetAccountProbe: ProfileRateLimitProbe(binaryURL: client.binaryURL)
                )
                SecureLogger.event("전환 요청 profile=\(profile.id.uuidString) cliForce=\(forceKillCLIApproved) pausedProducers=\(approvedCLIProducers.count)")
                let result = try await coordinator.switchAccount(
                    to: profile.id,
                    forceQuitApproved: forceQuitApproved,
                    closeConflictingProcessesApproved: closeConflictingProcessesApproved,
                    forceKillCLIApproved: forceKillCLIApproved,
                    approvedCLIProducers: approvedCLIProducers
                ) { [weak self] phase in
                    self?.phase = phase
                    self?.statusMessage = phase.koreanDescription
                    SecureLogger.event("계정 전환 단계=\(phase.rawValue)")
                }
                let isHostManaged = report.officialAppAuthenticationMode == .hostManaged
                currentAccount = isHostManaged ? nil : result.account
                storedAccount = result.account
                accountDisplayMode = isHostManaged ? .officialHostManaged : .switchVerified
                rateLimits = result.rateLimits
                rateLimitFailure = result.rateLimits == nil
                    ? rateLimitUnavailableMessage(for: result.account, requestFailed: false)
                    : nil
                rateLimitProfileID = profile.id
                if let limits = result.rateLimits {
                    profileRateLimits[profile.id] = ProfileRateLimitStatus(
                        account: result.account,
                        rateLimits: limits,
                        checkedAt: Date()
                    )
                }
                lastSnapshotComparison = result.snapshotChanges
                profiles = try await profileStore.loadProfiles()
                oneClickSwitchAvailability = AccountSwitchPreflightPolicy.evaluate(
                    credentialsStoreSetting: report.credentialsStoreSetting,
                    authFileExists: true,
                    officialAppAuthenticationMode: report.officialAppAuthenticationMode,
                    runtimeIdentityAvailable: true
                )
                statusMessage = isHostManaged
                    ? "저장 인증과 서버 한도 확인 완료 · 공식 앱의 실제 계정 확인 필요"
                    : "저장 인증 전환 및 서버 한도 확인 완료"
                if !result.snapshotChanges.modified.isEmpty {
                    statusMessage += " · 보호 파일 변경 \(result.snapshotChanges.modified.count)건 기록"
                }
            } catch SwitcherError.forceQuitApprovalRequired {
                isBusy = false
                phase = .idle
                let alert = NSAlert()
                alert.messageText = "공식 앱이 정상 종료되지 않았습니다"
                alert.informativeText = "저장되지 않은 작업이 손실될 수 있습니다. 강제 종료 후 전환을 계속할까요?"
                alert.addButton(withTitle: "강제 종료 후 계속")
                alert.addButton(withTitle: "취소")
                if alert.runModal() == .alertFirstButtonReturn {
                    performSwitch(
                        to: profile,
                        forceQuitApproved: true,
                        closeConflictingProcessesApproved: closeConflictingProcessesApproved,
                        forceKillCLIApproved: forceKillCLIApproved,
                        approvedCLIProducers: approvedCLIProducers
                    )
                } else {
                    statusMessage = "계정 전환을 취소했습니다"
                }
                return
            } catch SwitcherError.producerPauseApprovalRequired(let producers, let blockers) {
                isBusy = false
                phase = .idle
                let names = Array(Set(producers.map(\.safeDescription))).sorted().joined(separator: "\n")
                let alert = NSAlert()
                alert.messageText = "자동 작업을 잠시 멈추고 전환할까요?"
                alert.informativeText = "아래 작업이 CLI를 다시 실행하고 있습니다. 전환 동안 작업을 잠시 멈추고 아래 CLI를 모두 종료합니다. 응답하지 않는 CLI는 강제 종료하며 진행 중인 호출이 중단됩니다. 전환 후 작업을 자동 재개하고, 재개 실패 시 오류를 표시합니다.\n\n자동 작업:\n\(names)\n\n종료할 CLI:\n\(blockers.joined(separator: "\n"))"
                alert.addButton(withTitle: "작업 일시정지·CLI 종료 후 전환")
                alert.addButton(withTitle: "취소")
                if alert.runModal() == .alertFirstButtonReturn {
                    performSwitch(to: profile, forceQuitApproved: forceQuitApproved,
                                  closeConflictingProcessesApproved: true, forceKillCLIApproved: true,
                                  approvedCLIProducers: producers)
                } else {
                    statusMessage = "자동 작업을 유지하고 전환을 취소했습니다"
                }
                return
            } catch SwitcherError.activeProcessConflict(let blockers) {
                isBusy = false
                phase = .idle
                guard !closeConflictingProcessesApproved else {
                    statusMessage = SwitcherError.activeProcessConflict(blockers).localizedDescription
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Codex CLI 세션 \(blockers.count)개를 종료할까요?"
                alert.informativeText = "진행 중인 CLI 호출이 중단됩니다. 강제 종료를 선택하면 정상 종료에 응답하지 않는 CLI도 종료합니다. 자동 실행 작업이 새 CLI를 만들면 전환을 중단합니다.\n\n\(blockers.joined(separator: ", "))"
                alert.addButton(withTitle: "CLI 강제 종료 후 전환")
                alert.addButton(withTitle: "정상 종료 후 전환")
                alert.addButton(withTitle: "취소")
                let response = alert.runModal()
                if response == .alertFirstButtonReturn || response == .alertSecondButtonReturn {
                    performSwitch(
                        to: profile,
                        forceQuitApproved: forceQuitApproved,
                        closeConflictingProcessesApproved: true,
                        forceKillCLIApproved: response == .alertFirstButtonReturn,
                        approvedCLIProducers: approvedCLIProducers
                    )
                } else {
                    statusMessage = "CLI 세션을 유지하고 계정 전환을 취소했습니다"
                }
                return
            } catch SwitcherError.activeProcessTerminationFailed(let blockers) {
                isBusy = false
                phase = .idle
                SecureLogger.error(SwitcherError.activeProcessTerminationFailed(blockers).localizedDescription)
                guard !forceKillCLIApproved else {
                    statusMessage = "CLI가 다시 실행되었거나 종료를 확인하지 못했습니다. 계정 전환은 진행하지 않았습니다. 자동 실행 작업을 멈춘 뒤 다시 전환하세요."
                    return
                }
                let alert = NSAlert()
                alert.messageText = "응답하지 않는 CLI를 강제 종료할까요?"
                alert.informativeText = "진행 중인 CLI 호출이 끊깁니다. 공식 앱 로그아웃 없이 CLI를 종료하고 계정 전환을 다시 시도합니다.\n\n\(blockers.joined(separator: ", "))"
                alert.addButton(withTitle: "CLI 강제 종료 후 전환")
                alert.addButton(withTitle: "취소")
                if alert.runModal() == .alertFirstButtonReturn {
                    performSwitch(to: profile, forceQuitApproved: forceQuitApproved,
                                  closeConflictingProcessesApproved: true, forceKillCLIApproved: true,
                                  approvedCLIProducers: approvedCLIProducers)
                } else {
                    statusMessage = "CLI 강제 종료를 취소했습니다. 계정 인증은 변경하지 않았습니다."
                }
                return
            } catch SwitcherError.oneClickSwitchUnavailable(let reason) {
                phase = .idle
                oneClickSwitchAvailability = .unavailable(reason)
                statusMessage = SwitcherError.oneClickSwitchUnavailable(reason).localizedDescription
                SecureLogger.error(statusMessage)
            } catch SwitcherError.targetAuthenticationRejected {
                phase = .idle
                isBusy = false
                statusMessage = "\(profile.displayName) 재로그인 필요. 현재 계정과 실행 중 작업은 유지했습니다"
                profileRateLimitFailures[profile.id] = "재로그인 필요"
                SecureLogger.error("대상 계정 사전 인증 거부 profile=\(profile.id.uuidString); 앱/CLI 종료 및 공용 인증 교체 없음")
                let alert = NSAlert()
                alert.messageText = "\(profile.displayName) 계정으로 다시 로그인하세요"
                alert.informativeText = "저장된 인증을 서버가 거부해 전환 전에 중단했습니다. 브라우저에서 이 프로필과 같은 계정으로 로그인하세요. 다른 계정은 저장하지 않습니다."
                alert.addButton(withTitle: "브라우저로 재로그인")
                alert.addButton(withTitle: "닫기")
                if alert.runModal() == .alertFirstButtonReturn { reauthenticate(profile) }
                return
            } catch SwitcherError.accountVerificationFailed(let reason) {
                phase = .idle
                isBusy = false
                let safeReason = Redactor.redact(reason)
                statusMessage = "\(profile.displayName) 적용 검증 실패: \(safeReason). 전환을 완료하지 않았습니다"
                SecureLogger.error("계정 검증 실패: \(safeReason)")
                let alert = NSAlert()
                alert.messageText = "\(profile.displayName)의 저장 인증을 갱신할까요?"
                alert.informativeText = "선택한 계정의 인증을 확인하지 못해 전환을 완료하지 않았습니다. Device Code로 이 프로필의 인증을 다시 받은 뒤 재시도할 수 있습니다."
                alert.addButton(withTitle: "Device Code로 갱신")
                alert.addButton(withTitle: "닫기")
                if alert.runModal() == .alertFirstButtonReturn {
                    reauthenticate(profile, flow: .deviceCode)
                }
                return
            } catch {
                phase = .idle
                statusMessage = Redactor.redact(error.localizedDescription)
                SecureLogger.error(statusMessage)
            }
            isBusy = false
        }
    }

    private func reconcileActiveProfile(using identity: AccountIdentity) async throws {
        guard let email = identity.email,
              let profile = try? await profileStore.profile(matchingAccountEmail: email) else { return }
        try await profileStore.markActive(profile.id, identity: identity)
        profiles = try await profileStore.loadProfiles()
    }

    private func refreshProfileRateLimits(binaryURL: URL) async {
        let targetProfiles = profiles
        let store = profileStore
        let credentialCoordinator = profileCredentialCoordinator
        var warnings: [UUID: String] = [:]
        do {
            for group in try await store.duplicateIdentityGroups() {
                let names = group.map(\.displayName).joined(separator: ", ")
                for profile in group {
                    warnings[profile.id] = "동일 계정 연결: \(names) · 원래 계정을 다시 연결하세요"
                }
            }
        } catch {
            for profile in targetProfiles { warnings[profile.id] = "계정 연결 확인 실패 · 새로고침 필요" }
        }
        profileIdentityWarnings = warnings
        if !warnings.isEmpty {
            SecureLogger.info("계정 연결 확인 필요: 프로필 \(warnings.count)개 한도 표시·추천 제외")
        }
        let excludedIDs = Set(warnings.keys)
        for id in excludedIDs { profileRateLimits[id] = nil }
        let outcomes = await withTaskGroup(
            of: (UUID, ProfileRateLimitProbeResult?, String?).self,
            returning: [(UUID, ProfileRateLimitProbeResult?, String?)].self
        ) { group in
            for profile in targetProfiles where !excludedIDs.contains(profile.id) {
                group.addTask {
                    do {
                        let result = try await credentialCoordinator.probe(profileID: profile.id, binaryURL: binaryURL)
                        return (profile.id, result, nil)
                    } catch {
                        return (profile.id, nil, Redactor.redact(error.localizedDescription))
                    }
                }
            }

            var collected: [(UUID, ProfileRateLimitProbeResult?, String?)] = []
            for await outcome in group {
                collected.append(outcome)
            }
            return collected
        }

        var refreshed: [UUID: ProfileRateLimitStatus] = [:]
        var failures: [UUID: String] = [:]
        for (profileID, result, errorMessage) in outcomes {
            if let result, let limits = result.rateLimits {
                SecureLogger.info("저장 프로필 한도 조회 성공 id=\(profileID.uuidString) plan=\(limits.planType ?? "unknown") primaryRemaining=\(limits.primary?.remainingPercent.description ?? "none") secondaryRemaining=\(limits.secondary?.remainingPercent.description ?? "none")")
                refreshed[profileID] = ProfileRateLimitStatus(
                    account: result.account,
                    rateLimits: limits,
                    checkedAt: result.checkedAt
                )
            } else if let result {
                let requestFailed = result.rateLimitErrorDescription != nil
                failures[profileID] = result.rateLimitErrorDescription.map(SwitcherError.isAuthenticationRejection) == true
                    ? "재로그인 필요" : rateLimitUnavailableMessage(
                    for: result.account,
                    requestFailed: requestFailed
                )
                if let rateLimitError = result.rateLimitErrorDescription {
                    SecureLogger.error("저장 프로필 한도 응답 실패 id=\(profileID.uuidString) error=\(rateLimitError)")
                }
            } else if let errorMessage {
                failures[profileID] = SwitcherError.isAuthenticationRejection(errorMessage) ? "재로그인 필요" : "조회 실패 · 다시 확인"
                SecureLogger.error("저장 프로필 한도 조회 실패 id=\(profileID.uuidString) error=\(errorMessage)")
            }
        }
        profileRateLimits = refreshed
        profileRateLimitFailures = failures
        if let reloaded = try? await profileStore.loadProfiles() {
            profiles = reloaded
        }
    }

    private func refreshHostManagedRateLimitReference(using report: EnvironmentReport) async {
        await refreshAuthenticationFileRateLimitReference(using: report, updatesCurrentAccount: false)
    }

    private func refreshStoredAuthenticationRateLimitReference(using report: EnvironmentReport) async {
        await refreshAuthenticationFileRateLimitReference(using: report, updatesCurrentAccount: true)
    }

    private func refreshAuthenticationFileRateLimitReference(
        using report: EnvironmentReport,
        updatesCurrentAccount: Bool
    ) async {
        rateLimits = nil
        rateLimitProfileID = nil

        var account: AccountIdentity
        let authenticationFileLimits: AccountRateLimits?
        do {
            let result = try await readAuthenticationFileUsage()
            account = result.account
            authenticationFileLimits = result.rateLimits
            if let plan = authenticationFileLimits?.planType { account.planType = plan }
        } catch {
            rateLimitFailure = rateLimitUnavailableMessage(for: storedAccount, requestFailed: true)
            SecureLogger.error("auth.json 계정 한도 새로고침 실패: \(Redactor.redact(error.localizedDescription))")
            return
        }

        storedAccount = account
        if updatesCurrentAccount {
            currentAccount = account
        }
        rateLimits = authenticationFileLimits
        rateLimitFailure = authenticationFileLimits == nil
            ? rateLimitUnavailableMessage(for: account, requestFailed: false)
            : nil
        rateLimitProfileID = nil

        guard
            authenticationFileLimits != nil,
            let email = account.email,
            let profile = try? await profileStore.profile(matchingAccountEmail: email),
            profileIdentityWarnings[profile.id] == nil
        else { return }

        rateLimitProfileID = profile.id
        // Profile rows use their isolated probe, never a shared-home response
        // that may have raced an external account change.
        SecureLogger.info("auth.json 계정 한도 조회 성공 profile=\(profile.id.uuidString)")
    }

    private func readAuthenticationFileUsage() async throws -> ProfileRateLimitProbeResult {
        let data = try Data(contentsOf: paths.authFile, options: .mappedIfSafe)
        let result = try await DesktopAccountUsageProbe().read(
            secret: ProfileSecret(authCache: data, accountEmail: nil, planType: nil)
        )
        // The official app owns this file and can replace it during the HTTP
        // request. Do not label a response from the previous cache as current.
        guard try Data(contentsOf: paths.authFile, options: .mappedIfSafe) == data else {
            throw SwitcherError.fileOperation("조회 중 저장 인증이 변경되었습니다. 다시 새로고침하세요.")
        }
        return result
    }

    private func rateLimitUnavailableMessage(
        for account: AccountIdentity?,
        requestFailed: Bool
    ) -> String {
        switch account?.type.lowercased() {
        case "apikey", "amazonbedrock":
            return "ChatGPT 한도 조회 대상이 아닌 인증입니다"
        default:
            return requestFailed
                ? "한도 조회 실패 · 30초 후 자동 재시도"
                : "서버가 이 계정의 한도 정보를 제공하지 않았습니다"
        }
    }

    private func binaryURL(from report: EnvironmentReport) -> URL? {
        if let bundled = report.officialApp?.bundledCodexPath {
            return URL(fileURLWithPath: bundled)
        }
        if let cli = report.codexCLIPath {
            return URL(fileURLWithPath: cli)
        }
        return nil
    }

    private func appServerClient(from report: EnvironmentReport) -> CodexAppServerClient? {
        binaryURL(from: report).map { CodexAppServerClient(binaryURL: $0, codexHome: paths.codexHome) }
    }
}

extension SwitchPhase {
    var koreanDescription: String {
        switch self {
        case .idle: "대기 중"
        case .checkingTargetAccount: "전환할 계정의 서버 인증 확인 중"
        case .checkingProcesses: "실행 중인 Codex 작업 확인 중"
        case .closingConflictingProcesses: "승인된 Codex CLI 정상 종료 중"
        case .checkingAuthenticationSource: "인증 저장 방식 확인 중"
        case .snapshottingSessions: "세션 보호 스냅샷 생성 중"
        case .savingCurrentAccount: "현재 계정 저장 중"
        case .quittingOfficialApp: "공식 앱 종료 중"
        case .backingUpAuthentication: "긴급복구 백업 생성 중"
        case .replacingAuthentication: "인증 교체 중"
        case .validatingAccount: "새 계정 검증 중"
        case .verifyingAuthenticationIsolation: "인증 외 보호 상태 불변 확인 중"
        case .preservingProjectState: "프로젝트·고정 항목·대화 분류 보존 중"
        case .relaunchingOfficialApp: "공식 앱 재실행 중"
        case .verifyingSessionProtection: "세션 보호 상태 확인 중"
        case .verifyingProjectState: "전환 후 프로젝트·대화 분류 확인 중"
        case .rollingBack: "이전 인증으로 자동 롤백 중"
        case .completed: "완료"
        }
    }
}
