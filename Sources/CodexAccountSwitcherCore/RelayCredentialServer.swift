import Darwin
import Foundation

/// The menu application owns the unlocked vault. Requests use a user-only Unix
/// socket, so starting an inference request never starts another Keychain client.
public final class RelayCredentialServer: @unchecked Sendable {
    public typealias Handler = @Sendable (Data) async throws -> Data
    public static let shared = RelayCredentialServer()
    public let socketURL: URL
    private let handler: Handler
    private let stateLock = NSLock()
    private var listener: Int32 = -1
    private var ownershipLock: SwitchLock?

    public init(directory: URL = AccountRoutingStore().directory,
                handler: @escaping Handler = RelayCredentialCommand.response(to:)) {
        socketURL = directory.appending(path: "vault.sock")
        self.handler = handler
    }

    public func start() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard listener == -1 else { return }
        let directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        // Only the owner can connect; never relax a pre-existing directory.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else {
            throw SwitcherError.fileOperation("중계 폴더 접근 권한을 확인하세요")
        }
        let lock = try SwitchLock.acquire(at: directory.appending(path: "vault.lock"))
        let bytes = Array(socketURL.path.utf8CString)
        var address = sockaddr_un()
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw SwitcherError.fileOperation("중계 소켓 경로가 너무 깁니다")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SwitcherError.fileOperation("중계 소켓 생성 실패") }
        var started = false
        defer { if !started { Darwin.close(fd) } }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // vault.lock prevents removing another live server's socket.
        _ = unlink(socketURL.path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(socketURL.path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            throw SwitcherError.fileOperation("중계 소켓 시작 실패")
        }
        ownershipLock = lock
        listener = fd
        started = true
        DispatchQueue(label: "account-relay.accept").async { [self] in acceptRequests(fd) }
    }

    public func stop() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard listener >= 0 else { return }
        _ = shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        listener = -1
        _ = unlink(socketURL.path)
        ownershipLock = nil
    }

    private func acceptRequests(_ fd: Int32) {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else {
                if errno == EINTR { continue }
                return
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                Darwin.close(client)
                continue
            }
            // A stalled client cannot hold the accept loop indefinitely.
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSignal: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var request = Data(), buffer = [UInt8](repeating: 0, count: 4097)
            while request.count <= 4096, !request.contains(10) {
                let count = Darwin.read(client, &buffer, min(buffer.count, 4097 - request.count))
                if count <= 0 { break }
                request.append(contentsOf: buffer.prefix(count))
            }
            guard request.count <= 4096, request.last == 10 else {
                Darwin.close(client)
                continue
            }
            let input = request
            Task.detached { [handler] in
                defer { Darwin.close(client) }
                let response: Data
                do { response = try await handler(input) }
                catch { response = Data("{\"error\":\"authentication_unavailable\"}\n".utf8) }
                response.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let count = Darwin.write(client, base.advanced(by: offset), raw.count - offset)
                        if count <= 0 { break }
                        offset += count
                    }
                }
            }
        }
    }
}
