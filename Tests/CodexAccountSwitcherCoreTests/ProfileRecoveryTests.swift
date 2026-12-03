import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

final class ProfileRecoveryTests: XCTestCase {
    func testOrdinarySaveCannotReplaceIdentityOrCreateDuplicate() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EncryptedProfileStore(paths: TestFixtures.paths(root: root), vault: CryptoVault(keyStore: MemoryKeyStore()))
        let original = AccountProfile(displayName: "Original")
        let secret = makeSecret("original")
        _ = try await store.save(profile: original, secret: secret)
        do {
            _ = try await store.save(profile: original, secret: makeSecret("other"))
            XCTFail("Implicit identity replacement must fail")
        } catch SwitcherError.accountVerificationFailed { }
        do {
            _ = try await store.save(profile: AccountProfile(displayName: "Duplicate"), secret: secret)
            XCTFail("A duplicate must not be registered")
        } catch SwitcherError.accountAlreadyRegistered { }
        let saved = try await store.secret(for: original.id)
        let profiles = try await store.loadProfiles()
        XCTAssertEqual(saved.authCache, secret.authCache)
        XCTAssertEqual(profiles.count, 1)
    }

    func testExplicitReconnectionKeepsEncryptedOriginalAndDoesNotReuseHistory() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TestFixtures.paths(root: root)
        let vault = CryptoVault(keyStore: MemoryKeyStore())
        let store = EncryptedProfileStore(paths: paths, vault: vault)
        let profile = AccountProfile(displayName: "Stable name")
        let original = makeSecret("original")
        _ = try await store.save(profile: profile, secret: original)
        _ = try await store.save(profile: profile, secret: makeSecret("second"), replacingAccount: true)
        _ = try await store.save(profile: profile, secret: makeSecret("third"), replacingAccount: true)
        let history = paths.applicationSupport.appending(path: "ProfileHistory/\(profile.id.uuidString)")
        let versions = try FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
        XCTAssertEqual(versions.count, 2)
        let savedEmails = try versions.map { version -> String? in
            let data = try Data(contentsOf: version.appending(path: "profile.casprofile"))
            XCTAssertNil(data.range(of: original.authCache))
            XCTAssertEqual(try AtomicFileWriter().permissions(of: version), 0o700)
            XCTAssertEqual(try AtomicFileWriter().permissions(of: version.appending(path: "profile.casprofile")), 0o600)
            return try JSONDecoder().decode(ProfileSecret.self, from: vault.decrypt(data)).accountEmail
        }
        XCTAssertEqual(Set(savedEmails.compactMap { $0 }), ["original@example.com", "second@example.com"])
        let current = try await store.secret(for: profile.id)
        XCTAssertEqual(current.accountEmail, "third@example.com")
    }

    func testExplicitReconnectionCannotTakeAnotherRegisteredAccount() async throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EncryptedProfileStore(paths: TestFixtures.paths(root: root), vault: CryptoVault(keyStore: MemoryKeyStore()))
        let a = AccountProfile(displayName: "A"), b = AccountProfile(displayName: "B")
        _ = try await store.save(profile: a, secret: makeSecret("a"))
        _ = try await store.save(profile: b, secret: makeSecret("b"))
        do {
            _ = try await store.save(profile: b, secret: makeSecret("a"), replacingAccount: true)
            XCTFail("Explicit reconnection still cannot merge accounts")
        } catch SwitcherError.accountAlreadyRegistered { }
        let saved = try await store.secret(for: b.id)
        XCTAssertEqual(saved.accountEmail, "b@example.com")
    }

    func testSuccessiveSwitchBackupsPreserveEveryAccount() throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TestFixtures.paths(root: root)
        let vault = CryptoVault(keyStore: MemoryKeyStore())
        let store = RecoveryStore(paths: paths, vault: vault)
        let inputs = ["a", "b", "c"].map(TestFixtures.authentication)
        for input in inputs { try store.createBackup(from: input) }
        let history = try FileManager.default.contentsOfDirectory(at: paths.recoveryDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "latest.recovery" }
        XCTAssertEqual(history.count, 3)
        let recovered = try history.map { try vault.decrypt(Data(contentsOf: $0)) }
        XCTAssertEqual(Set(recovered), Set(inputs))
        XCTAssertEqual(try vault.decrypt(Data(contentsOf: paths.latestRecoveryFile)), inputs.last)
    }

    func testFirstNewBackupRetainsLegacyLatestRecovery() throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TestFixtures.paths(root: root)
        let vault = CryptoVault(keyStore: MemoryKeyStore())
        let original = TestFixtures.authentication("legacy")
        try FileManager.default.createDirectory(at: paths.recoveryDirectory, withIntermediateDirectories: true)
        try AtomicFileWriter().write(vault.encrypt(original), to: paths.latestRecoveryFile)
        let store = RecoveryStore(paths: paths, vault: vault)
        try store.createBackup(from: TestFixtures.authentication("new"))
        let versions = try FileManager.default.contentsOfDirectory(at: paths.recoveryDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "latest.recovery" }
        XCTAssertEqual(versions.count, 2)
        let recovered = try versions.map { try vault.decrypt(Data(contentsOf: $0)) }
        XCTAssertTrue(recovered.contains(original))
    }

    private func makeSecret(_ name: String) -> ProfileSecret {
        ProfileSecret(authCache: TestFixtures.authentication(name), accountEmail: "\(name)@example.com", planType: "pro")
    }
}
