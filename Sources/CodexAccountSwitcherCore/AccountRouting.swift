import Foundation

public struct AccountRoutingState: Codable, Sendable {
    public var version = 1
    public var threads: [String: String] = [:]
    public init() {}
}

public struct AccountRoutingSession: Decodable, Identifiable, Sendable {
    public var threadID: String
    public var model: String?
    public var profileID: String?
    public var completed: Bool?
    public var interrupted: Bool?
    public var event: String
    public var id: String { threadID }
}

/// Only profile IDs are persisted here. OAuth credentials remain in the vault.
public struct AccountRoutingStore: Sendable {
    public let directory: URL
    public init(paths: SwitcherPaths = SwitcherPaths()) {
        directory = paths.applicationSupport.appending(path: "Routing")
    }
    public var stateFile: URL { directory.appending(path: "selection.json") }
    public var auditFile: URL { directory.appending(path: "requests.jsonl") }
    public func recentSessions() throws -> [AccountRoutingSession] {
        guard FileManager.default.fileExists(atPath: auditFile.path) else { return [] }
        let handle = try FileHandle(forReadingFrom: auditFile)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size > 262144 ? size - 262144 : 0)
        let data = try handle.readToEnd() ?? Data()
        var sessions: [String: AccountRoutingSession] = [:]
        var order: [String] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
            guard let session = try? JSONDecoder().decode(AccountRoutingSession.self, from: Data(line.utf8)),
                  sessions[session.threadID] == nil else { continue }
            sessions[session.threadID] = session
            order.append(session.threadID)
        }
        return order.prefix(20).compactMap { sessions[$0] }
    }
    public func read() throws -> AccountRoutingState {
        guard FileManager.default.fileExists(atPath: stateFile.path) else { return AccountRoutingState() }
        let state = try JSONDecoder().decode(AccountRoutingState.self, from: Data(contentsOf: stateFile))
        guard state.version == 1 else { throw SwitcherError.fileOperation("계정 중계 설정 버전을 확인하세요") }
        return state
    }
    public func select(profileID: UUID?, threadID: String) throws {
        guard UUID(uuidString: threadID) != nil else {
            throw SwitcherError.fileOperation("기존 채팅 ID가 올바르지 않습니다")
        }
        let lock = try SwitchLock.acquire(at: directory.appending(path: "selection.lock"))
        defer { withExtendedLifetime(lock) {} }
        var state = try read()
        state.threads[threadID.lowercased()] = profileID?.uuidString
        try AtomicFileWriter().write(JSONEncoder().encode(state), to: stateFile)
    }
}

public enum RelayCredentialCommand {
    /// Internal pipe protocol used by the router. Never run it with inherited
    /// stdout: its only consumer is the authenticated local router process.
    public static func run() async -> Int32 {
        do {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            FileHandle.standardOutput.write(try await response(to: data))
            return 0
        } catch {
            FileHandle.standardError.write(Data("계정 중계 인증을 읽거나 검증하지 못했습니다. 해당 계정을 다시 확인하세요.\n".utf8))
            return 1
        }
    }

    public static func response(to data: Data) async throws -> Data {
            guard data.count <= 4096,
                  let request = try JSONSerialization.jsonObject(with: data) as? [String: String],
                  let operation = request["operation"],
                  let profile = request["profileID"].flatMap(UUID.init(uuidString:)) else {
                throw SwitcherError.profileNotFound
            }
            let coordinator = ProfileCredentialCoordinator()
            if operation == "select" {
                guard let thread = request["threadID"], UUID(uuidString: thread) != nil,
                      let binary = OfficialAppLocator().locate()?.bundledCodexPath else {
                    throw SwitcherError.officialAppNotFound
                }
                try await coordinator.select(profileID: profile, threadID: thread, binaryURL: URL(fileURLWithPath: binary))
                return try output(["selected": true, "profileID": profile.uuidString, "threadID": thread.lowercased()])
            } else if operation == "credential" {
                guard let binary = OfficialAppLocator().locate()?.bundledCodexPath else {
                    throw SwitcherError.officialAppNotFound
                }
                let credential = try await coordinator.credential(profileID: profile, binaryURL: URL(fileURLWithPath: binary))
                return try output(credential)
            } else { throw SwitcherError.fileOperation("지원하지 않는 중계 요청") }
    }

    public static func extract(_ auth: Data, now: Date = Date()) throws -> [String: String] {
        guard let root = try JSONSerialization.jsonObject(with: auth) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty,
              let accountID = tokens["account_id"] as? String, !accountID.isEmpty else {
            throw SwitcherError.invalidAuthenticationCache
        }
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { throw SwitcherError.invalidAuthenticationCache }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let decoded = Data(base64Encoded: payload),
              let claims = try JSONSerialization.jsonObject(with: decoded) as? [String: Any],
              let expiry = claims["exp"] as? Double,
              expiry > now.timeIntervalSince1970 + 120 else {
            throw SwitcherError.targetAuthenticationRejected
        }
        return ["accessToken": token, "accountID": accountID]
    }

    private static func output(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(10)
        return data
    }
}
