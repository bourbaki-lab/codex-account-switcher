import Foundation

public enum LoginFlow: Sendable {
    case browser
    case deviceCode
}

public struct LoginChallenge: Equatable, Sendable {
    public var loginID: String
    public var verificationURL: URL
    public var userCode: String?

    public init(loginID: String, verificationURL: URL, userCode: String?) {
        self.loginID = loginID
        self.verificationURL = verificationURL
        self.userCode = userCode
    }
}

public struct AccountRegistrationService: Sendable {
    private let binaryURL: URL
    private let profileStore: EncryptedProfileStore
    private let paths: SwitcherPaths
    private let writer = AtomicFileWriter()

    public init(binaryURL: URL, profileStore: EncryptedProfileStore, paths: SwitcherPaths = SwitcherPaths()) {
        self.binaryURL = binaryURL
        self.profileStore = profileStore
        self.paths = paths
    }

    public func register(
        flow: LoginFlow = .browser,
        displayName: String? = nil,
        replacing profileToReplace: AccountProfile? = nil,
        preservingIdentity: Bool = false,
        presentChallenge: @escaping @Sendable (LoginChallenge) async -> Bool
    ) async throws -> AccountProfile {
        let existing = try await profileStore.loadProfiles()
        if let profileToReplace,
           !existing.contains(where: { $0.id == profileToReplace.id }) {
            throw SwitcherError.profileNotFound
        }

        let temporaryHome = FileManager.default.temporaryDirectory
            .appending(path: "codex-account-switcher-login-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: temporaryHome,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer {
            SecureTemporaryFile.removeBestEffort(at: temporaryHome.appending(path: "auth.json"))
            try? FileManager.default.removeItem(at: temporaryHome)
        }
        let config = Data("cli_auth_credentials_store = \"file\"\n".utf8)
        try writer.write(config, to: temporaryHome.appending(path: "config.toml"))

        let connection = AppServerConnection(binaryURL: binaryURL, codexHome: temporaryHome)
        defer { connection.stop() }
        try await connection.start()

        async let completion = connection.waitForNotification(method: "account/login/completed", timeout: 600)
        let params: JSONValue
        switch flow {
        case .browser:
            params = .object([
                "type": .string("chatgpt"),
                "useHostedLoginSuccessPage": .bool(true),
                "appBrand": .string("chatgpt")
            ])
        case .deviceCode:
            params = .object(["type": .string("chatgptDeviceCode")])
        }
        let start = try await connection.request(method: "account/login/start", params: params)
        guard
            let loginID = start["loginId"]?.stringValue,
            let urlString = start[flow == .browser ? "authUrl" : "verificationUrl"]?.stringValue,
            let url = URL(string: urlString)
        else {
            throw SwitcherError.appServer("로그인 시작 응답 형식이 올바르지 않습니다")
        }
        let challenge = LoginChallenge(
            loginID: loginID,
            verificationURL: url,
            userCode: start["userCode"]?.stringValue
        )
        guard await presentChallenge(challenge) else {
            _ = try? await connection.request(
                method: "account/login/cancel",
                params: .object(["loginId": .string(loginID)])
            )
            throw SwitcherError.accountVerificationFailed("사용자가 로그인을 취소했습니다")
        }
        let completed = try await completion
        guard completed["success"]?.boolValue == true else {
            let message = completed["error"]?.stringValue ?? "로그인이 완료되지 않았습니다"
            throw SwitcherError.accountVerificationFailed(Redactor.redact(message))
        }

        let accountResult = try await connection.request(
            method: "account/read",
            params: .object(["refreshToken": .bool(false)])
        )
        guard let identity = try CodexAppServerClient.parseAccount(accountResult) else {
            throw SwitcherError.accountVerificationFailed("로그인 후 계정 정보가 없습니다")
        }
        let authFile = temporaryHome.appending(path: "auth.json")
        let authData = try Data(contentsOf: authFile, options: .mappedIfSafe)
        try AuthCacheValidator.validate(authData)

        // Browser login can take minutes. Serialize only its final publication
        // with refresh/selection, then resolve the latest profile under the lock.
        let lock = try await SwitchLock.acquireWaiting(at: paths.switchLockFile)
        defer { withExtendedLifetime(lock) {} }
        if let profileToReplace,
           !(try await profileStore.loadProfiles()).contains(where: { $0.id == profileToReplace.id }) {
            throw SwitcherError.profileNotFound
        }
        let matchingProfile: AccountProfile?
        if let email = identity.email {
            matchingProfile = try await profileStore.profile(matchingAccountEmail: email)
        } else {
            matchingProfile = nil
        }
        if let profileToReplace,
           let matchingProfile,
           matchingProfile.id != profileToReplace.id {
            throw SwitcherError.accountAlreadyRegistered(matchingProfile.displayName)
        }
        let targetProfile = profileToReplace ?? matchingProfile
        let requestedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = requestedName.flatMap { $0.isEmpty ? nil : $0 }
            ?? targetProfile?.displayName
            ?? "\((identity.planType ?? "ChatGPT").capitalized) Account \(existing.count + 1)"
        let profile = AccountProfile(
            id: targetProfile?.id ?? UUID(),
            displayName: resolvedName,
            maskedEmail: Redactor.maskEmail(identity.email),
            planType: identity.planType,
            createdAt: targetProfile?.createdAt ?? Date(),
            lastValidatedAt: Date(),
            isActive: profileToReplace == nil || preservingIdentity ? (targetProfile?.isActive ?? false) : false
        )
        let secret = ProfileSecret(
            authCache: authData,
            accountEmail: identity.email,
            planType: identity.planType
        )
        // Reauthentication is not permission to replace the account behind an
        // existing nickname. save rejects changed account IDs/emails atomically.
        return try await profileStore.save(
            profile: profile, secret: secret,
            replacingAccount: profileToReplace != nil && !preservingIdentity
        )
    }
}
