import Foundation
import Darwin
import XCTest
@testable import CodexAccountSwitcherCore

final class AccountRoutingTests: XCTestCase {
    func testThreadSelectionDoesNotChangeAuthenticationOrOtherThreads() throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TestFixtures.paths(root: root)
        try TestFixtures.populateSharedState(paths)
        try AtomicFileWriter().write(TestFixtures.authentication("desktop"), to: paths.authFile)
        let before = try Data(contentsOf: paths.authFile)
        let store = AccountRoutingStore(paths: paths)
        let a = UUID(), b = UUID(), profile = UUID()
        try store.select(profileID: profile, threadID: a.uuidString)
        try store.select(profileID: UUID(), threadID: b.uuidString)
        XCTAssertEqual(try store.read().threads[a.uuidString.lowercased()], profile.uuidString)
        try store.select(profileID: nil, threadID: b.uuidString)
        XCTAssertEqual(try store.read().threads.count, 1)
        XCTAssertEqual(try Data(contentsOf: paths.authFile), before)
        XCTAssertEqual(try AtomicFileWriter().permissions(of: store.stateFile), 0o600)
        XCTAssertThrowsError(try store.select(profileID: profile, threadID: "../../invalid"))
    }
    func testCredentialExtractionNeverReturnsRefreshTokenAndRejectsExpiredToken() throws {
        func auth(expiry: Double) throws -> Data {
            let claim = try JSONSerialization.data(withJSONObject: ["exp": expiry])
                .base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            return try JSONSerialization.data(withJSONObject: ["tokens": [
                "access_token": "header.\(claim).signature", "account_id": "test-account", "refresh_token": "never-export"
            ]])
        }
        let now = Date(timeIntervalSince1970: 1000)
        let result = try RelayCredentialCommand.extract(auth(expiry: 2000), now: now)
        XCTAssertEqual(Set(result.keys), ["accessToken", "accountID"])
        XCTAssertFalse(result.values.contains("never-export"))
        XCTAssertThrowsError(try RelayCredentialCommand.extract(auth(expiry: 1100), now: now))
    }

    func testVaultSocketServesRepeatedClientsWithPrivatePermissions() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cas-socket-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let server = RelayCredentialServer(directory: root) { data in
            let request = try JSONSerialization.jsonObject(with: data) as! [String: String]
            return Data("{\"echo\":\"\(request["marker"]!)\"}\n".utf8)
        }
        try server.start()
        defer { server.stop() }
        XCTAssertEqual(try AtomicFileWriter().permissions(of: server.socketURL), 0o600)
        let duplicate = RelayCredentialServer(directory: root)
        XCTAssertThrowsError(try duplicate.start())
        let socketPath = server.socketURL.path
        for index in 0..<3 {
            let received = try await Task.detached {
                let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { throw SwitcherError.fileOperation("test socket") }
                defer { Darwin.close(fd) }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var address = sockaddr_un()
                address.sun_family = sa_family_t(AF_UNIX)
                address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
                let bytes = Array(socketPath.utf8CString)
                withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
                let status = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard status == 0 else { throw SwitcherError.fileOperation("test connect") }
                let request = Data("{\"marker\":\"\(index)\"}\n".utf8)
                _ = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                var buffer = [UInt8](repeating: 0, count: 128)
                let count = Darwin.read(fd, &buffer, buffer.count)
                guard count > 0 else { throw SwitcherError.fileOperation("test read") }
                return String(decoding: buffer.prefix(count), as: UTF8.self)
            }.value
            XCTAssertEqual(received, "{\"echo\":\"\(index)\"}\n")
        }
    }
}
