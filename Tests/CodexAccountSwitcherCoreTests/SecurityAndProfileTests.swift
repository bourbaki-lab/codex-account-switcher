import CryptoKit
import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

final class SecurityAndProfileTests: XCTestCase {
    func testAutomaticRefreshRejectsAnotherAccountAndPreservesOriginalSecret() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EncryptedProfileStore(paths: TestFixtures.paths(root: root), vault: CryptoVault(keyStore: MemoryKeyStore()))
        let profile = AccountProfile(displayName: "Original")
        let original = TestFixtures.authentication("original")
        _ = try await store.save(profile: profile, secret: ProfileSecret(
            authCache: original, accountEmail: "original@example.com", planType: "pro"
        ))
        do {
            try await store.updateCachedAuthentication(profileID: profile.id,
                authCache: TestFixtures.authentication("other"),
                identity: AccountIdentity(type: "chatgpt", email: "other@example.com", planType: "prolite", requiresOpenAIAuth: true))
            XCTFail("Cross-account refresh must fail")
        } catch { XCTAssertTrue(error is SwitcherError) }
        let saved = try await store.secret(for: profile.id)
        XCTAssertEqual(saved.authCache, original)
        XCTAssertEqual(saved.accountEmail, "original@example.com")
    }

    func testIdentityComparisonChecksAccountIDEvenWhenEmailMatches() {
        func secret(_ id: String) -> ProfileSecret {
            ProfileSecret(authCache: Data("{\"tokens\":{\"account_id\":\"\(id)\"}}".utf8),
                          accountEmail: "same@example.com", planType: "pro")
        }
        XCTAssertTrue(ProfileIdentity.matches(secret("a"), secret("a")))
        XCTAssertFalse(ProfileIdentity.matches(secret("a"), secret("b")))
    }

    func testDuplicateProfilesAreReportedAndEmailLookupRefusesFirstMatch() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EncryptedProfileStore(paths: TestFixtures.paths(root: root), vault: CryptoVault(keyStore: MemoryKeyStore()))
        let a = AccountProfile(displayName: "A")
        let b = AccountProfile(displayName: "B")
        for profile in [a, b] {
            _ = try await store.save(profile: profile, secret: ProfileSecret(
                authCache: TestFixtures.authentication(profile.displayName), accountEmail: profile.id == a.id ? "same@example.com" : "other@example.com", planType: "prolite"
            ))
        }
        // Simulate a legacy on-disk duplicate without allowing new duplicate registrations.
        let profileDirectory = TestFixtures.paths(root: root).profilesDirectory
        try Data(contentsOf: profileDirectory.appending(path: "\(a.id.uuidString).casprofile")).write(to: profileDirectory.appending(path: "\(b.id.uuidString).casprofile"))
        let groups = try await store.duplicateIdentityGroups()
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(Set(groups[0].map(\.id)), [a.id, b.id])
        do {
            _ = try await store.profile(matchingAccountEmail: "same@example.com")
            XCTFail("Ambiguous lookup must fail")
        } catch { XCTAssertTrue(error is SwitcherError) }
        // Explicitly reconnecting B to its original account resolves the warning.
        _ = try await store.save(profile: b, secret: ProfileSecret(
            authCache: TestFixtures.authentication("restored"), accountEmail: "restored@example.com", planType: "pro"
        ), replacingAccount: true)
        let repaired = try await store.duplicateIdentityGroups()
        XCTAssertTrue(repaired.isEmpty)
        let matched = try await store.profile(matchingAccountEmail: "same@example.com")
        XCTAssertEqual(matched?.id, a.id)
    }

    func testAESGCMRoundTripAndTamperRejection() throws {
        let vault = CryptoVault(keyStore: MemoryKeyStore())
        let plaintext = TestFixtures.authentication("account-a")
        let encrypted = try vault.encrypt(plaintext)
        XCTAssertNotEqual(encrypted, plaintext)
        XCTAssertEqual(try vault.decrypt(encrypted), plaintext)

        var tampered = encrypted
        tampered[tampered.index(before: tampered.endIndex)] ^= 0x01
        XCTAssertThrowsError(try vault.decrypt(tampered))
    }

    func testSystemKeychainGeneratesStable256BitKey() throws {
        let store = SystemKeychainStore(
            service: "com.bourbaki-lab.CodexAccountSwitcher.tests.\(UUID().uuidString)",
            account: "test-key"
        )
        defer { try? store.deleteKey() }
        let first = try store.loadOrCreateKey().withUnsafeBytes { Data($0) }
        let second = try store.loadOrCreateKey().withUnsafeBytes { Data($0) }
        XCTAssertEqual(first.count, 32)
        XCTAssertEqual(first, second)
    }

    /// Every name here is made up for the test. The real item of this app is never touched.
    private func renamedStores() -> (former: SystemKeychainStore, current: SystemKeychainStore) {
        let id = UUID().uuidString
        let formerService = "com.example.former.CodexAccountSwitcher.tests.\(id)"
        return (
            SystemKeychainStore(service: formerService, account: "test-key-\(id)", formerDigests: []),
            SystemKeychainStore(
                service: "com.example.current.CodexAccountSwitcher.tests.\(id)",
                account: "test-key-\(id)",
                formerDigests: [FormerKeychainKey.digest(of: formerService)]
            )
        )
    }

    func testKeyFromFormerIdentifierStillOpensSavedProfiles() throws {
        let (former, current) = renamedStores()
        defer { try? former.deleteKey(); try? current.deleteKey() }
        let plaintext = TestFixtures.authentication("account-a")
        let saved = try CryptoVault(keyStore: former).encrypt(plaintext)

        XCTAssertEqual(try CryptoVault(keyStore: current).decrypt(saved), plaintext)

        // It has its own copy now, and the former one is still there for an older build.
        XCTAssertEqual(try CryptoVault(keyStore: former).decrypt(saved), plaintext)
        try former.deleteKey()
        XCTAssertEqual(try CryptoVault(keyStore: current).decrypt(saved), plaintext)
    }

    func testCurrentKeyWinsOverFormerKey() throws {
        let (former, current) = renamedStores()
        defer { try? former.deleteKey(); try? current.deleteKey() }
        let own = try current.loadOrCreateKey().withUnsafeBytes { Data($0) }
        let old = try former.loadOrCreateKey().withUnsafeBytes { Data($0) }

        XCTAssertNotEqual(own, old)
        XCTAssertEqual(try current.loadOrCreateKey().withUnsafeBytes { Data($0) }, own)
    }

    func testKeyOfAnUnknownServiceIsNotTaken() throws {
        let (former, _) = renamedStores()
        let stranger = SystemKeychainStore(service: former.service + ".other", account: former.account, formerDigests: ["0"])
        defer { try? former.deleteKey(); try? stranger.deleteKey() }
        let old = try former.loadOrCreateKey().withUnsafeBytes { Data($0) }

        XCTAssertNotEqual(try stranger.loadOrCreateKey().withUnsafeBytes { Data($0) }, old)
    }

    func testDeletingTheKeyDeletesTheFormerOneToo() throws {
        let (former, current) = renamedStores()
        defer { try? former.deleteKey(); try? current.deleteKey() }
        let old = try former.loadOrCreateKey().withUnsafeBytes { Data($0) }
        _ = try current.loadOrCreateKey()

        try current.deleteKey()

        XCTAssertNotEqual(try current.loadOrCreateKey().withUnsafeBytes { Data($0) }, old)
    }

    func testUnusableFormerKeyStopsInsteadOfMakingANewOne() throws {
        let (former, current) = renamedStores()
        defer { try? former.deleteKey(); try? current.deleteKey() }
        let status = SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: former.service,
            kSecAttrAccount as String: former.account,
            kSecValueData as String: Data("short".utf8)
        ] as CFDictionary, nil)
        XCTAssertEqual(status, errSecSuccess)

        XCTAssertThrowsError(try current.loadOrCreateKey())
        XCTAssertThrowsError(try current.loadOrCreateKey(), "the failed attempt must not leave a new key behind")
    }

    func testProcessKeyCacheReadsBackingStoreOnlyOnceUntilDeletion() throws {
        let backing = CountingKeyStore()
        let cached = ProcessCachedSecretKeyStore(backing: backing)

        let first = try cached.loadOrCreateKey().withUnsafeBytes { Data($0) }
        let second = try cached.loadOrCreateKey().withUnsafeBytes { Data($0) }

        XCTAssertEqual(first, second)
        XCTAssertEqual(backing.loadCount, 1)

        try cached.deleteKey()
        _ = try cached.loadOrCreateKey()

        XCTAssertEqual(backing.deleteCount, 1)
        XCTAssertEqual(backing.loadCount, 2)
    }

    func testAuthCacheValidatorRejectsMalformedAndCredentialFreeJSON() throws {
        XCTAssertThrowsError(try AuthCacheValidator.validate(Data("not-json".utf8)))
        XCTAssertThrowsError(try AuthCacheValidator.validate(Data("{\"theme\":\"dark\"}".utf8)))
        XCTAssertNoThrow(try AuthCacheValidator.validate(TestFixtures.authentication("valid")))
    }

    func testEncryptedProfileMetadataRoundTrip() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TestFixtures.paths(root: root)
        let store = EncryptedProfileStore(paths: paths, vault: CryptoVault(keyStore: MemoryKeyStore()))
        let profile = AccountProfile(
            displayName: "Pro Account 1",
            maskedEmail: "u***@example.com",
            planType: "pro",
            isActive: true
        )
        let auth = TestFixtures.authentication("profile-secret")
        _ = try await store.save(
            profile: profile,
            secret: ProfileSecret(authCache: auth, accountEmail: "user@example.com", planType: "pro")
        )
        let loaded = try await store.loadProfiles()
        XCTAssertEqual(loaded, [profile])
        let loadedSecret = try await store.secret(for: profile.id)
        XCTAssertEqual(loadedSecret.authCache, auth)

        let encryptedURL = paths.profilesDirectory.appending(path: "\(profile.id.uuidString).casprofile")
        let encrypted = try Data(contentsOf: encryptedURL)
        XCTAssertNil(encrypted.range(of: Data("profile-secret".utf8)))
        XCTAssertEqual(try AtomicFileWriter().permissions(of: encryptedURL), 0o600)
        XCTAssertEqual(try AtomicFileWriter().permissions(of: paths.profileMetadataFile), 0o600)
    }

    func testProfileStoreSupportsMoreThanTwoAccounts() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EncryptedProfileStore(paths: TestFixtures.paths(root: root), vault: CryptoVault(keyStore: MemoryKeyStore()))
        for index in 1...5 {
            _ = try await store.save(
                profile: AccountProfile(displayName: "Account \(index)"),
                secret: ProfileSecret(authCache: TestFixtures.authentication("\(index)"), accountEmail: "u\(index)@example.com", planType: "pro")
            )
        }

        let profiles = try await store.loadProfiles()
        XCTAssertEqual(profiles.count, 5)
        XCTAssertEqual(profiles.map(\.displayName), (1...5).map { "Account \($0)" })
    }

    func testProfileLookupMatchesStoredEmailCaseInsensitively() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EncryptedProfileStore(paths: TestFixtures.paths(root: root), vault: CryptoVault(keyStore: MemoryKeyStore()))
        let profile = AccountProfile(displayName: "Existing Account")
        _ = try await store.save(
            profile: profile,
            secret: ProfileSecret(
                authCache: TestFixtures.authentication("existing"),
                accountEmail: "User@Example.com",
                planType: "pro"
            )
        )

        let matched = try await store.profile(matchingAccountEmail: "user@example.com")

        XCTAssertEqual(matched?.id, profile.id)
    }

    func testSavingExistingProfileReplacesSecretWithoutCreatingDuplicate() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EncryptedProfileStore(paths: TestFixtures.paths(root: root), vault: CryptoVault(keyStore: MemoryKeyStore()))
        var profile = AccountProfile(displayName: "Reusable Slot")
        _ = try await store.save(
            profile: profile,
            secret: ProfileSecret(
                authCache: TestFixtures.authentication("old"),
                accountEmail: "old@example.com",
                planType: "free"
            )
        )

        profile.maskedEmail = "n***@example.com"
        profile.planType = "pro"
        _ = try await store.save(
            profile: profile,
            secret: ProfileSecret(
                authCache: TestFixtures.authentication("new"),
                accountEmail: "new@example.com",
                planType: "pro"
            ), replacingAccount: true
        )

        let profiles = try await store.loadProfiles()
        let secret = try await store.secret(for: profile.id)
        XCTAssertEqual(profiles, [profile])
        XCTAssertEqual(secret.accountEmail, "new@example.com")
        XCTAssertEqual(secret.authCache, TestFixtures.authentication("new"))
    }

    func testRedactionAndEmailMasking() {
        let raw = "authorization=Bearer abc.def access_token=secret sk-abcdefghijk eyJabcdefghijklm user@example.com"
        let redacted = Redactor.redact(raw)
        XCTAssertFalse(redacted.contains("abc.def"))
        XCTAssertFalse(redacted.contains("abcdefghijk"))
        XCTAssertFalse(redacted.contains("user@example.com"))
        XCTAssertEqual(Redactor.maskEmail("user@example.com"), "u***@example.com")
    }

    func testRedactionRemovesQuotedJSONTokenValues() {
        let raw = #"{"access_token":"fixture-access-token-json","refresh_token": "fixture-refresh-token-json", "id_token":"fixture-id-token-json", "authorization":"Bearer fixture-bearer-token"}"#
        let redacted = Redactor.redact(raw)

        XCTAssertFalse(redacted.contains("fixture-access-token-json"))
        XCTAssertFalse(redacted.contains("fixture-refresh-token-json"))
        XCTAssertFalse(redacted.contains("fixture-id-token-json"))
        XCTAssertFalse(redacted.contains("fixture-bearer-token"))
        XCTAssertEqual(
            redacted,
            #"{"access_token":"[REDACTED]","refresh_token": "[REDACTED]", "id_token":"[REDACTED]", "authorization":"[REDACTED]"}"#
        )
    }
}

private final class CountingKeyStore: SecretKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keyData: Data?
    private var loads = 0
    private var deletes = 0

    var loadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return loads
    }

    var deleteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deletes
    }

    func loadOrCreateKey() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        loads += 1
        if let keyData { return SymmetricKey(data: keyData) }
        let generated = Data((0..<32).map(UInt8.init))
        keyData = generated
        return SymmetricKey(data: generated)
    }

    func deleteKey() throws {
        lock.lock()
        defer { lock.unlock() }
        deletes += 1
        keyData = nil
    }
}
