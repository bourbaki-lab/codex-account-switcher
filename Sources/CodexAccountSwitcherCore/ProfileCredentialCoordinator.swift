import Foundation

/// Serializes the complete read/probe/save transaction with every account
/// switch, including transactions started by a different process or UI task.
public struct ProfileCredentialCoordinator: Sendable {
    typealias Probe = @Sendable (ProfileSecret, URL, Bool) async throws -> ProfileRateLimitProbeResult

    private let paths: SwitcherPaths
    private let store: EncryptedProfileStore
    private let readProbe: Probe
    private let readDesktopProbe: Probe
    private let lockTimeout: Duration

    public init(paths: SwitcherPaths = SwitcherPaths(), store: EncryptedProfileStore? = nil) {
        self.init(paths: paths, store: store ?? EncryptedProfileStore(paths: paths),
                  desktopProbe: { secret, _, _ in try await DesktopAccountUsageProbe().read(secret: secret) },
                  probe: { secret, binary, forceRefresh in
                      try await ProfileRateLimitProbe(binaryURL: binary, forceRefresh: forceRefresh).read(secret: secret)
                  })
    }

    init(paths: SwitcherPaths, store: EncryptedProfileStore, lockTimeout: Duration = .seconds(30),
         desktopProbe: Probe? = nil,
         probe: @escaping Probe) {
        self.paths = paths
        self.store = store
        self.lockTimeout = lockTimeout
        self.readProbe = probe
        self.readDesktopProbe = desktopProbe ?? probe
    }

    public func probe(profileID: UUID, binaryURL: URL) async throws -> ProfileRateLimitProbeResult {
        let lock = try await SwitchLock.acquireWaiting(at: paths.switchLockFile, timeout: lockTimeout)
        defer { withExtendedLifetime(lock) {} }
        return try await probeLocked(profileID: profileID, binaryURL: binaryURL, forceRefresh: false)
    }

    public func select(profileID: UUID, threadID: String, binaryURL: URL) async throws {
        guard UUID(uuidString: threadID) != nil else {
            throw SwitcherError.fileOperation("기존 채팅 ID가 올바르지 않습니다")
        }
        let lock = try await SwitchLock.acquireWaiting(at: paths.switchLockFile, timeout: lockTimeout)
        defer { withExtendedLifetime(lock) {} }
        let result = try await probeLocked(profileID: profileID, binaryURL: binaryURL, forceRefresh: false)
        guard result.rateLimits != nil else {
            throw SwitcherError.appServer(result.rateLimitErrorDescription ?? "대상 계정 서버 검증 실패")
        }
        try AccountRoutingStore(paths: paths).select(profileID: profileID, threadID: threadID)
    }

    public func credential(profileID: UUID, binaryURL: URL) async throws -> [String: String] {
        let lock = try await SwitchLock.acquireWaiting(at: paths.switchLockFile, timeout: lockTimeout)
        defer { withExtendedLifetime(lock) {} }
        // Read only after acquiring the lock: another consumer may have already
        // refreshed this profile while we waited. Valid reads never rewrite it.
        let current = try await latestSecret(profileID: profileID)
        if let credential = try? RelayCredentialCommand.extract(current.secret.authCache) {
            return credential
        }
        // The desktop owns its rotating token. Never refresh its copied cache.
        guard !current.isDesktopAccount else { throw SwitcherError.targetAuthenticationRejected }
        let result = try await probeLocked(profileID: profileID, binaryURL: binaryURL, forceRefresh: true)
        return try RelayCredentialCommand.extract(result.refreshedAuthCache)
    }

    public func delete(profileID: UUID) async throws {
        let lock = try await SwitchLock.acquireWaiting(at: paths.switchLockFile, timeout: lockTimeout)
        defer { withExtendedLifetime(lock) {} }
        let routing = AccountRoutingStore(paths: paths)
        let selectionLock = try await SwitchLock.acquireWaiting(
            at: routing.directory.appending(path: "selection.lock"), timeout: lockTimeout
        )
        defer { withExtendedLifetime(selectionLock) {} }
        let selected = try routing.read().threads.filter { UUID(uuidString: $0.value) == profileID }
            .map(\.key).sorted()
        guard selected.isEmpty else {
            let examples = selected.prefix(3).map { String($0.prefix(8)) }.joined(separator: ", ")
            throw SwitcherError.fileOperation("이 계정을 사용하는 대화가 \(selected.count)개 있습니다 (\(examples)). 해당 대화의 계정을 먼저 변경하세요.")
        }
        try await store.delete(profileID)
    }

    private func latestSecret(profileID: UUID) async throws -> (secret: ProfileSecret, isDesktopAccount: Bool) {
        var secret = try await store.secret(for: profileID)
        if let current = desktopAuthentication(matching: secret) {
            try AuthCacheValidator.validate(current)
            secret.authCache = current
            return (secret, true)
        }
        return (secret, false)
    }

    private func desktopAuthentication(matching secret: ProfileSecret) -> Data? {
        guard let account = ProfileIdentity.accountID(in: secret.authCache),
              let current = try? Data(contentsOf: paths.authFile),
              ProfileIdentity.accountID(in: current) == account else { return nil }
        return current
    }

    /// Caller owns switch.lock throughout this method, including the save.
    private func probeLocked(profileID: UUID, binaryURL: URL, forceRefresh: Bool) async throws -> ProfileRateLimitProbeResult {
        let current = try await latestSecret(profileID: profileID)
        if current.isDesktopAccount {
            // Do not send an expired desktop cache to an isolated CLI, which
            // might try to consume the desktop's rotating refresh token.
            _ = try RelayCredentialCommand.extract(current.secret.authCache)
        }
        var result = if current.isDesktopAccount {
            try await readDesktopProbe(current.secret, binaryURL, false)
        } else {
            try await readProbe(current.secret, binaryURL, forceRefresh)
        }
        // The official desktop does not participate in switch.lock. If it has
        // refreshed its cache during our probe, its current cache is authoritative;
        // persisting the isolated probe's older snapshot would undo that refresh.
        if let desktop = desktopAuthentication(matching: current.secret) {
            try AuthCacheValidator.validate(desktop)
            result.refreshedAuthCache = desktop
        }
        try await store.updateCachedAuthentication(
            profileID: profileID, authCache: result.refreshedAuthCache, identity: result.account
        )
        return result
    }
}
