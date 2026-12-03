import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

final class DesktopAccountUsageProbeTests: XCTestCase {
    func testUsageMapsAccountAndWindowDurationsWithoutChangingAuthentication() throws {
        let secret = try Self.secret()
        let result = try DesktopAccountUsageProbe.parse(Self.response(), secret: secret)
        XCTAssertEqual(result.account.email, "fixture@example.test")
        XCTAssertEqual(result.account.planType, "pro")
        XCTAssertEqual(result.rateLimits?.primary?.usedPercent, 27)
        XCTAssertEqual(result.rateLimits?.primary?.windowDurationMinutes, 300)
        XCTAssertEqual(result.rateLimits?.primary?.resetsAt, Date(timeIntervalSince1970: 2_000_000_000))
        XCTAssertEqual(result.rateLimits?.secondary?.windowDurationMinutes, 10_080)
        XCTAssertEqual(result.rateLimits?.resetCredits?.availableCount, 2)
        XCTAssertEqual(result.refreshedAuthCache, secret.authCache)
    }

    func testUsageRejectsDifferentAccountOrDifferentEmail() throws {
        let secret = try Self.secret()
        XCTAssertThrowsError(try DesktopAccountUsageProbe.parse(Self.response(account: "different-account"), secret: secret))
        XCTAssertThrowsError(try DesktopAccountUsageProbe.parse(Self.response(email: "other@example.test"), secret: secret))
    }

    func testSharedAuthenticationCanDiscoverEmailButStillRequiresAccountIDMatch() throws {
        var secret = try Self.secret()
        secret.accountEmail = nil
        XCTAssertEqual(try DesktopAccountUsageProbe.parse(Self.response(), secret: secret).account.email, "fixture@example.test")
        XCTAssertThrowsError(try DesktopAccountUsageProbe.parse(Self.response(account: "wrong"), secret: secret))
    }

    func testUnauthorizedUsageDoesNotRetryOrExposeRefreshToken() async throws {
        let transport = UnauthorizedTransport()
        let probe = DesktopAccountUsageProbe(transport: transport.read)
        let secret = try Self.secret()
        do {
            _ = try await probe.read(secret: secret)
            XCTFail("401 must be rejected")
        } catch SwitcherError.targetAuthenticationRejected { }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.httpMethod, "GET")
        XCTAssertEqual(requests.first?.url?.absoluteString, "https://chatgpt.com/backend-api/wham/usage")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "chatgpt-account-id"), "fixture-account")
        XCTAssertFalse(requests.first?.allHTTPHeaderFields?.values.contains(where: { $0.contains("fixture-refresh-secret") }) ?? true)
        XCTAssertNil(requests.first?.httpBody)
    }

    func testMissingLimitsIsNotMisrepresentedAsSuccessfulPreflight() throws {
        let result = try DesktopAccountUsageProbe.parse(Self.response(includeLimits: false), secret: Self.secret())
        XCTAssertNil(result.rateLimits)
        XCTAssertNotNil(result.rateLimitErrorDescription)
    }

    func testForbiddenIsReportedAsHTTPFailureRatherThanAssumedExpiredAuthentication() async throws {
        let probe = DesktopAccountUsageProbe { _ in (Data(), 403) }
        do {
            _ = try await probe.read(secret: Self.secret())
            XCTFail("403 must be rejected")
        } catch SwitcherError.appServer(let message) {
            XCTAssertTrue(message.contains("HTTP 403"))
        }
    }

    private static func secret() throws -> ProfileSecret {
        let claims = try JSONSerialization.data(withJSONObject: ["exp": Date().timeIntervalSince1970 + 3600])
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let auth = try JSONSerialization.data(withJSONObject: ["tokens": [
            "access_token": "header.\(claims).signature", "account_id": "fixture-account",
            "refresh_token": "fixture-refresh-secret"
        ]])
        return ProfileSecret(authCache: auth, accountEmail: "fixture@example.test", planType: "pro")
    }

    private static func response(account: String = "fixture-account", email: String = "fixture@example.test",
                                 includeLimits: Bool = true) throws -> Data {
        var value: [String: Any] = ["account_id": account, "email": email, "plan_type": "pro",
                                   "rate_limit_reset_credits": ["available_count": 2]]
        if includeLimits {
            value["rate_limit"] = [
                "primary_window": ["used_percent": 27, "limit_window_seconds": 18_000, "reset_at": 2_000_000_000],
                "secondary_window": ["used_percent": 12, "limit_window_seconds": 604_800, "reset_at": 2_000_400_000]
            ]
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    private actor UnauthorizedTransport {
        var requests: [URLRequest] = []
        func read(_ request: URLRequest) async throws -> (Data, Int) {
            requests.append(request)
            return (Data(), 401)
        }
    }
}
