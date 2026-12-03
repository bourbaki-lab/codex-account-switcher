import Foundation

/// Reads the desktop account's usage using only its current access token.
/// It never starts an isolated CLI or consumes a rotating refresh token.
public struct DesktopAccountUsageProbe: ProfileAccountProbing {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    private let transport: Transport

    public init() { transport = Self.fetch }
    init(transport: @escaping Transport) { self.transport = transport }

    public func read(secret: ProfileSecret) async throws -> ProfileRateLimitProbeResult {
        let credential = try RelayCredentialCommand.extract(secret.authCache)
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(credential["accessToken"]!)", forHTTPHeaderField: "Authorization")
        request.setValue(credential["accountID"]!, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, status) = try await transport(request)
        guard status == 200 else {
            if status == 401 { throw SwitcherError.targetAuthenticationRejected }
            throw SwitcherError.appServer("현재 앱 계정 한도 조회 실패 (HTTP \(status))")
        }
        return try Self.parse(data, secret: secret)
    }

    static func parse(_ data: Data, secret: ProfileSecret) throws -> ProfileRateLimitProbeResult {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let expectedAccount = ProfileIdentity.accountID(in: secret.authCache),
              response["account_id"] as? String == expectedAccount,
              let email = response["email"] as? String, !email.isEmpty else {
            throw SwitcherError.accountVerificationFailed("현재 앱 계정의 한도 응답이 저장 프로필과 다릅니다")
        }
        if let expectedEmail = secret.accountEmail,
           email.caseInsensitiveCompare(expectedEmail) != .orderedSame {
            throw SwitcherError.accountVerificationFailed("현재 앱 계정의 이메일이 저장 프로필과 다릅니다")
        }
        let plan = response["plan_type"] as? String ?? secret.planType
        let identity = AccountIdentity(type: "chatgpt", email: email, planType: plan, requiresOpenAIAuth: true)
        let limits: AccountRateLimits?
        if let rateLimit = response["rate_limit"] as? [String: Any] {
            let resetCredits: RateLimitResetCredits?
            if let reset = response["rate_limit_reset_credits"] as? [String: Any],
               let count = reset["available_count"] as? Int {
                resetCredits = RateLimitResetCredits(availableCount: max(0, count), credits: nil)
            } else { resetCredits = nil }
            limits = AccountRateLimits(
                limitID: "codex", planType: plan,
                primary: try window(rateLimit["primary_window"]),
                secondary: try window(rateLimit["secondary_window"]),
                resetCredits: resetCredits
            )
        } else { limits = nil }
        return ProfileRateLimitProbeResult(
            account: identity, rateLimits: limits,
            rateLimitErrorDescription: limits == nil ? "현재 앱 계정 한도 정보가 응답에 없습니다" : nil,
            refreshedAuthCache: secret.authCache
        )
    }

    private static func window(_ value: Any?) throws -> RateLimitWindow? {
        guard let value, !(value is NSNull) else { return nil }
        guard let object = value as? [String: Any],
              let used = object["used_percent"] as? Double, used.isFinite else {
            throw SwitcherError.appServer("현재 앱 계정 한도 구간 형식이 올바르지 않습니다")
        }
        let seconds = object["limit_window_seconds"] as? Double
        let minutes = seconds.flatMap { $0.isFinite && $0 >= 0 && $0 < Double(Int.max) ? Int(ceil($0 / 60)) : nil }
        let reset = (object["reset_at"] as? Double).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        return RateLimitWindow(usedPercent: used, windowDurationMinutes: minutes, resetsAt: reset)
    }

    private static func fetch(_ request: URLRequest) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw SwitcherError.appServer("현재 앱 계정 한도 응답을 확인하지 못했습니다")
        }
        return (data, response.statusCode)
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
