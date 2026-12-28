import Foundation
import XCTest
@testable import GoCodexBar

final class GeminiRemoteUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    func testReadsTheTokenInsideTheGoKeyringWrapper() throws {
        let token = try GeminiOAuthToken(nativeData: Self.native(expiry: "2027-01-15T08:00:00.123456789+07:00"))
        XCTAssertEqual(token.accessToken, "old-access")
        XCTAssertEqual(token.refreshToken, "refresh-1")
        XCTAssertEqual(token.expiry, ISO8601DateFormatter.codexDate(from: "2027-01-15T01:00:00Z"))
        XCTAssertNil(GeminiOAuthToken.date("not a date"))
    }

    func testFindsEachBundledSecretOnce() {
        let secret = "GOCSPX-" + String(repeating: "a", count: 28)
        let other = "GOCSPX-" + String(repeating: "B", count: 27) + "_"
        let data = Data("x\(secret)nextstring\(other)\(secret)GOCSPX-short!".utf8)
        XCTAssertEqual(GeminiOAuthClient.secrets(in: data), [secret, other])
    }

    func testRenewsAnExpiredTokenWithTheSecretGoogleAcceptsAndReadsTheSummary() async throws {
        let calls = Calls()
        let remote = GeminiRemoteUsage(load: { request in
            calls.add(request)
            switch request.url?.absoluteString {
            case GeminiRemoteUsage.tokenURL.absoluteString:
                let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                XCTAssertTrue(body.contains("refresh_token=refresh-1"))
                XCTAssertTrue(body.contains("grant_type=refresh_token"))
                return body.contains("client_secret=right")
                    ? Self.reply(#"{"access_token":"new-access","expires_in":3600}"#)
                    : Self.reply(#"{"error":"invalid_client"}"#, status: 401)
            case let url? where url.hasSuffix(":loadCodeAssist"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
                return Self.reply(#"{"cloudaicompanionProject":"proj-1","currentTier":{"id":"standard-tier"}}"#)
            case let url? where url.hasSuffix(":retrieveUserQuotaSummary"):
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]
                XCTAssertEqual(body?["project"], "proj-1")
                return Self.reply(Self.summary)
            default:
                XCTFail("Unexpected \(request.url?.absoluteString ?? "")")
                return Self.reply("{}", status: 500)
            }
        }, findSecrets: { ["wrong", "right"] })
        let profile = try Self.profile(expiry: "2020-01-01T00:00:00Z")

        let usage = try await remote.usage(for: profile, now: self.now)
        XCTAssertEqual(usage.email, "me@example.com")
        XCTAssertEqual(usage.source, GeminiRemoteUsage.source)
        XCTAssertEqual(usage.plan, "Paid")
        XCTAssertEqual(usage.windows.map(\.title), ["Gemini Session"])
        XCTAssertEqual(usage.windows.first?.remainingPercent, 40)
        XCTAssertEqual(calls.tokenRequests, 2)

        _ = try await remote.usage(for: profile, now: self.now.addingTimeInterval(60))
        // The renewed access token and the accepted secret are reused.
        XCTAssertEqual(calls.tokenRequests, 2)
    }

    func testAValidTokenIsUsedWithoutRenewal() async throws {
        let calls = Calls()
        let remote = GeminiRemoteUsage(load: { request in
            calls.add(request)
            if request.url!.absoluteString.hasSuffix(":loadCodeAssist") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer old-access")
                return Self.reply(#"{"cloudaicompanionProject":{"id":"proj-1"},"paidTier":{"name":"Google AI Pro"}}"#)
            }
            return Self.reply(Self.summary)
        }, findSecrets: { XCTFail("No renewal needed"); return [] })
        let usage = try await remote.usage(for: try Self.profile(expiry: "2027-01-15T01:00:00Z"), now: self.now)
        XCTAssertEqual(usage.plan, "Google AI Pro")
        XCTAssertEqual(calls.tokenRequests, 0)
    }

    func testARevokedLoginAsksToSignInAgain() async throws {
        let remote = GeminiRemoteUsage(load: { _ in Self.reply(#"{"error":"invalid_grant"}"#, status: 400) },
                                       findSecrets: { ["right"] })
        do {
            _ = try await remote.usage(for: try Self.profile(expiry: "2020-01-01T00:00:00Z"), now: self.now)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? GeminiRemoteUsageError, .signInAgain)
        }
    }

    func testFallsBackToPerModelQuotaWhenTheSummaryIsUnavailable() async throws {
        let remote = GeminiRemoteUsage(load: { request in
            switch request.url!.absoluteString {
            case let url where url.hasSuffix(":loadCodeAssist"): Self.reply(#"{"currentTier":{"id":"free-tier"}}"#)
            case let url where url.hasSuffix(":retrieveUserQuotaSummary"): Self.reply("{}", status: 404)
            case let url where url.hasSuffix(":fetchAvailableModels"):
                Self.reply(#"""
                {"models":{"gemini-3-pro":{"displayName":"Gemini 3 Pro",
                  "quotaInfo":{"remainingFraction":0.25,"resetTime":"2027-01-15T01:00:00Z"}},
                  "claude-sonnet":{"displayName":"Claude Sonnet","quotaInfo":{"remainingFraction":1}}}}
                """#)
            default: Self.reply("{}", status: 500)
            }
        }, findSecrets: { [] })
        let usage = try await remote.usage(for: try Self.profile(expiry: "2027-01-15T01:00:00Z"), now: self.now)
        XCTAssertEqual(usage.plan, "Free")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: usage.windows.map { ($0.id, $0.remainingPercent) }),
                       ["Gemini": 25, "Claude/GPT": 100])
    }

    func testAddsGeminiQuotaWhenTheSummaryCoversOnlyOtherModels() async throws {
        let remote = GeminiRemoteUsage(load: { request in
            switch request.url!.absoluteString {
            case let url where url.hasSuffix(":loadCodeAssist"): Self.reply(#"{"cloudaicompanionProject":"p"}"#)
            case let url where url.hasSuffix(":retrieveUserQuotaSummary"):
                Self.reply(#"""
                {"groups":[{"displayName":"Claude and GPT models","buckets":[
                  {"bucketId":"3p-weekly","remainingFraction":0.9,"window":"weekly"},
                  {"bucketId":"3p-5h","remainingFraction":0.5,"window":"5h"}]}]}
                """#)
            case let url where url.hasSuffix(":fetchAvailableModels"):
                Self.reply(#"""
                {"models":{"gemini-3-pro":{"displayName":"Gemini 3 Pro","quotaInfo":{"remainingFraction":0.1}},
                  "claude-opus":{"displayName":"Claude Opus","quotaInfo":{"remainingFraction":0.2}}}}
                """#)
            default: Self.reply("{}", status: 500)
            }
        }, findSecrets: { [] })
        let usage = try await remote.usage(for: try Self.profile(expiry: "2027-01-15T01:00:00Z"), now: self.now)
        // The summary's Claude/GPT windows win over the per-model Claude figure.
        XCTAssertEqual(usage.windows.map(\.title), ["Gemini Session", "Claude/GPT Session", "Claude/GPT Weekly"])
        XCTAssertEqual(usage.windows.map(\.remainingPercent), [10, 50, 90])
    }

    func testResolvesHubUserAgentWithMinimumFloorAndFallsBackToProductionSummary() async throws {
        XCTAssertEqual(GeminiRemoteUsage.resolvedHubVersion(nil), "2.38.0")
        XCTAssertEqual(GeminiRemoteUsage.resolvedHubVersion("2.9.1"), "2.38.0")
        XCTAssertEqual(GeminiRemoteUsage.resolvedHubVersion("2.42.0"), "2.42.0")
        XCTAssertEqual(GeminiRemoteUsage.resolvedHubVersion("invalid"), "2.38.0")

        let remote = GeminiRemoteUsage(load: { request in
            XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("antigravity/hub/2.42.0 ") == true)
            switch request.url!.absoluteString {
            case let url where url.hasSuffix(":loadCodeAssist"):
                return Self.reply(#"{"cloudaicompanionProject":"p","paidTier":{"name":"Google AI Pro"}}"#)
            case let url where url.contains("daily-cloudcode-pa"):
                return Self.reply("{}", status: 503)
            case let url where url.contains("cloudcode-pa") && url.hasSuffix(":retrieveUserQuotaSummary"):
                return Self.reply(#"""
                {"groups":[
                  {"displayName":"Gemini Models","buckets":[
                    {"bucketId":"gemini-weekly","remainingFraction":0.87,"resetTime":"2027-01-20T05:00:00Z","window":"weekly"},
                    {"bucketId":"gemini-5h","remainingFraction":0.96,"resetTime":"2027-01-15T05:00:00Z","window":"5h"}]},
                  {"displayName":"Claude and GPT models",
                   "description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
                   "buckets":[
                    {"bucketId":"3p-weekly","remainingFraction":1,"window":"weekly"},
                    {"bucketId":"3p-5h","remainingFraction":1,"window":"5h"}]}
                ]}
                """#)
            default:
                XCTFail("Unexpected \(request.url?.absoluteString ?? "")")
                return Self.reply("{}", status: 500)
            }
        }, findSecrets: { [] }, hubVersion: "2.42.0")

        let usage = try await remote.usage(for: try Self.profile(expiry: "2027-01-15T01:00:00Z"), now: self.now)
        XCTAssertEqual(usage.windows.map(\.title), ["Gemini Session", "Gemini Weekly", "Claude Session", "Claude Weekly"])
        XCTAssertEqual(usage.windows.map(\.shortTitle), ["Session", "Weekly", "Claude Session", "Claude Weekly"])
        XCTAssertEqual(usage.windows.map(\.remainingPercent), [96, 87, 100, 100])
    }

    func testRefusesLoginsWhoseQuotaWouldBeAPlaceholder() async throws {
        let remote = GeminiRemoteUsage(load: { _ in
            Self.reply(#"{"ineligibleTiers":[{"reasonCode":"GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT"}]}"#)
        }, findSecrets: { [] })
        do {
            _ = try await remote.usage(for: try Self.profile(expiry: "2027-01-15T01:00:00Z"), now: self.now)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? GeminiRemoteUsageError, .unsupportedLogin)
        }
    }

    func testLiveRemoteUsageWithAntigravitysLogin() async throws {
        guard ProcessInfo.processInfo.environment["GO_CODEX_BAR_TEST_LIVE_GEMINI"] == "1" else {
            throw XCTSkip("Opt-in Google quota check with Antigravity's login")
        }
        let profile = try XCTUnwrap(GeminiAuthStore().current())
        // Two hours ahead, so the access token is renewed and the bundled client secret is exercised too.
        let usage = try await GeminiRemoteUsage().usage(for: profile, now: Date().addingTimeInterval(7200))
        XCTAssertEqual(usage.email, profile.email)
        XCTAssertFalse(usage.windows.isEmpty)
        print("plan:", usage.plan ?? "-", usage.windows.map { "\($0.title)=\($0.remainingPercent ?? -1)" })
    }

    // MARK: - Fixtures

    private static let summary = #"""
    {"groups":[{"displayName":"Gemini","buckets":[{"bucketId":"gemini-5h","displayName":"5 hour",
      "remainingFraction":0.4,"resetTime":"2027-01-15T01:00:00Z","window":"5h"}]}]}
    """#

    private static func native(expiry: String) -> Data {
        let json = #"""
        {"auth_method":"consumer","id_token_email":"me@example.com",
         "token":{"access_token":"old-access","token_type":"Bearer","refresh_token":"refresh-1","expiry":"\#(expiry)"}}
        """#
        return Data((GeminiCredentialProfile.wrapper + Data(json.utf8).base64EncodedString()).utf8)
    }

    private static func profile(expiry: String) throws -> GeminiCredentialProfile {
        try GeminiCredentialProfile(nativeData: self.native(expiry: expiry))
    }

    private static func reply(_ body: String, status: Int = 200) -> (Data, URLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: status,
                                          httpVersion: nil, headerFields: nil)!)
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func add(_ request: URLRequest) { self.lock.withLock { self.urls.append(request.url!) } }
    var tokenRequests: Int { self.lock.withLock { self.urls.filter { $0 == GeminiRemoteUsage.tokenURL }.count } }
}
