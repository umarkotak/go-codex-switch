import Foundation
import XCTest
@testable import GoCodexBar

final class ClaudeTokenRefreshTests: XCTestCase {
    private var home: URL!

    override func setUp() {
        super.setUp()
        self.home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        StubURLProtocol.reset()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.home)
        UserDefaults.standard.removeObject(forKey: "claudeLoginsHeldByOlderSessions")
        StubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Credential JSON

    func testDecodesExpiryAndAccountFromClaudeCodeJSON() throws {
        let data = Self.credentials(access: "a", refresh: "r", expiresIn: 3600, uuid: "u-1")
        let credentials = try ClaudeAuthStore.decode(data)
        XCTAssertEqual(credentials.accountUUID, "u-1")
        let expiresAt = try XCTUnwrap(credentials.expiresAt)
        XCTAssertEqual(expiresAt.timeIntervalSinceNow, 3600, accuracy: 5)
        XCTAssertFalse(credentials.accessTokenExpires(within: 60))
        XCTAssertTrue(credentials.accessTokenExpires(within: 2 * 3600))
        XCTAssertTrue(try ClaudeAuthStore.decode(Data(#"{"claudeAiOauth":{"accessToken":"a"}}"#.utf8))
            .accessTokenExpires(within: 0))
    }

    func testApplyingRenewalKeepsOtherFields() throws {
        let data = Self.credentials(access: "old", refresh: "old-r", expiresIn: -60, uuid: "u-1", mcp: "keep")
        let now = Date()
        let token = ClaudeTokenResponse(accessToken: "new", refreshToken: "new-r", expiresIn: 28800, refreshTokenExpiresIn: nil)

        let renewed = try ClaudeCredentialsJSON.applying(token, to: data, now: now)
        let credentials = try ClaudeAuthStore.decode(renewed)
        XCTAssertEqual(credentials.accessToken, "new")
        XCTAssertEqual(credentials.refreshToken, "new-r")
        XCTAssertEqual(credentials.accountUUID, "u-1")
        XCTAssertEqual(try XCTUnwrap(credentials.expiresAt).timeIntervalSince(now), 28800, accuracy: 1)
        XCTAssertEqual(Self.mcp(renewed), "keep")
        XCTAssertEqual(Self.login(renewed)["subscriptionType"] as? String, "max")

        let sameRefresh = ClaudeTokenResponse(accessToken: "n2", refreshToken: nil, expiresIn: 60, refreshTokenExpiresIn: nil)
        XCTAssertEqual(try ClaudeAuthStore.decode(ClaudeCredentialsJSON.applying(sameRefresh, to: data)).refreshToken, "old-r")
    }

    func testActivateKeepsCurrentMCPSignIns() throws {
        let store = ClaudeAuthStore(homeURL: self.home, environment: [:], keychain: nil)
        try Self.write(Self.credentials(access: "a", refresh: "r", expiresIn: 3600, uuid: "u-a", mcp: "current"),
                       to: store.credentialsURL)

        try store.activate(Self.credentials(access: "b", refresh: "rb", expiresIn: 3600, uuid: "u-b", mcp: "stale"))

        let written = try Data(contentsOf: store.credentialsURL)
        XCTAssertEqual(try ClaudeAuthStore.decode(written).accessToken, "b")
        XCTAssertEqual(Self.mcp(written), "current")
    }

    func testRecognizesInvalidGrant() {
        XCTAssertTrue(ClaudeTokenRefresher.isInvalidGrant(statusCode: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8)))
        XCTAssertTrue(ClaudeTokenRefresher.isInvalidGrant(
            statusCode: 400, body: Data(#"{"error":{"type":"invalid_grant"}}"#.utf8)))
        XCTAssertFalse(ClaudeTokenRefresher.isInvalidGrant(statusCode: 400, body: Data(#"{"error":"server_error"}"#.utf8)))
        XCTAssertFalse(ClaudeTokenRefresher.isInvalidGrant(statusCode: 500, body: Data(#"{"error":"invalid_grant"}"#.utf8)))
    }

    // MARK: - Background renewal

    @MainActor
    func testRefreshRenewsIdleSavedLoginsAndLeavesSignedInOneAlone() async throws {
        let store = ClaudeAuthStore(homeURL: self.home, environment: [:], keychain: nil)
        let live = Self.credentials(access: "live-a", refresh: "live-r", expiresIn: 4 * 3600, uuid: "u-live", mcp: "live")
        try Self.write(live, to: store.credentialsURL)
        // An older copy of the signed-in login: synced to the live one, never renewed here.
        try store.save(Self.credentials(access: "old-a", refresh: "old-r", expiresIn: 3600, uuid: "u-live"),
                       email: "live@example.com")
        try store.save(Self.credentials(access: "idle-a", refresh: "idle-r", expiresIn: -60, uuid: "u-idle", mcp: "idle"),
                       email: "idle@example.com")
        try store.save(Self.credentials(access: "dead-a", refresh: "dead-r", expiresIn: -60, uuid: "u-dead"),
                       email: "dead@example.com")
        try store.save(Self.credentials(access: "fresh-a", refresh: "fresh-r", expiresIn: 5 * 3600, uuid: "u-fresh"),
                       email: "fresh@example.com")

        let model = self.model(store: store)
        await model.refreshClaudeAccounts()

        XCTAssertEqual(StubURLProtocol.spentRefreshTokens.sorted(), ["dead-r", "idle-r"])

        let idle = try ClaudeAuthStore.decode(XCTUnwrap(store.savedData(email: "idle@example.com")))
        XCTAssertEqual(idle.accessToken, "renewed-idle-r")
        XCTAssertEqual(idle.refreshToken, "next-idle-r")
        XCTAssertFalse(idle.accessTokenExpires(within: 7 * 3600))
        XCTAssertEqual(Self.mcp(try XCTUnwrap(store.savedData(email: "idle@example.com"))), "idle")

        XCTAssertEqual(try ClaudeAuthStore.decode(XCTUnwrap(store.savedData(email: "dead@example.com"))).refreshToken, "dead-r")
        XCTAssertEqual(try XCTUnwrap(store.savedData(email: "live@example.com")), live)
        XCTAssertEqual(try Data(contentsOf: store.credentialsURL), live)

        let accounts = Dictionary(uniqueKeysWithValues: model.claudeAccounts.map { ($0.email, $0) })
        XCTAssertEqual(model.activeClaudeEmail, "live@example.com")
        XCTAssertEqual(accounts["live@example.com"]?.isSaved, true)
        XCTAssertNil(accounts["idle@example.com"]?.usageError)
        XCTAssertNotNil(accounts["idle@example.com"]?.usage)
        XCTAssertTrue(accounts["dead@example.com"]?.usageError?.contains("claude /login") == true)

        // A rejected token is not spent again.
        StubURLProtocol.spentRefreshTokens = []
        await model.refreshClaudeAccounts()
        XCTAssertEqual(StubURLProtocol.spentRefreshTokens, [])
    }

    @MainActor
    func testSwitchRenewsExpiredTargetAndKeepsOutgoingLogin() async throws {
        let store = ClaudeAuthStore(homeURL: self.home, environment: [:], keychain: nil)
        let live = Self.credentials(access: "live-a", refresh: "live-r", expiresIn: 4 * 3600, uuid: "u-live", mcp: "live")
        try Self.write(live, to: store.credentialsURL)
        try store.save(Self.credentials(access: "old-a", refresh: "old-r", expiresIn: 3600, uuid: "u-live"),
                       email: "live@example.com")
        try store.save(Self.credentials(access: "idle-a", refresh: "idle-r", expiresIn: -60, uuid: "u-idle", mcp: "idle"),
                       email: "idle@example.com")
        let model = self.model(store: store)

        await model.switchClaudeTo(email: "idle@example.com")

        XCTAssertNil(model.errorMessage)
        let active = try Data(contentsOf: store.credentialsURL)
        XCTAssertEqual(try ClaudeAuthStore.decode(active).accessToken, "renewed-idle-r")
        XCTAssertEqual(Self.mcp(active), "live")
        XCTAssertEqual(try XCTUnwrap(store.savedData(email: "live@example.com")), live)
        XCTAssertEqual(model.activeClaudeEmail, "idle@example.com")
    }

    @MainActor
    func testSwitchRefusesASignInThatCanNoLongerRenew() async throws {
        let store = ClaudeAuthStore(homeURL: self.home, environment: [:], keychain: nil)
        let live = Self.credentials(access: "live-a", refresh: "live-r", expiresIn: 4 * 3600, uuid: "u-live")
        try Self.write(live, to: store.credentialsURL)
        try store.save(live, email: "live@example.com")
        try store.save(Self.credentials(access: "dead-a", refresh: "dead-r", expiresIn: -60, uuid: "u-dead"),
                       email: "dead@example.com")
        let model = self.model(store: store)

        await model.switchClaudeTo(email: "dead@example.com")

        XCTAssertTrue(model.errorMessage?.contains("claude /login") == true, model.errorMessage ?? "nil")
        XCTAssertEqual(try Data(contentsOf: store.credentialsURL), live)
    }

    // MARK: - Helpers

    @MainActor
    private func model(store: ClaudeAuthStore) -> AppModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return AppModel(
            claudeAuthStore: store,
            claudeAPI: ClaudeAPI(session: session),
            claudeTokenRefresher: ClaudeTokenRefresher(session: session))
    }

    private static func credentials(
        access: String, refresh: String, expiresIn: TimeInterval, uuid: String, mcp: String = "none") -> Data
    {
        let object: [String: Any] = [
            "claudeAiOauth": [
                "accessToken": access,
                "refreshToken": refresh,
                "expiresAt": Int64((Date().timeIntervalSince1970 + expiresIn) * 1000),
                "refreshTokenExpiresAt": Int64((Date().timeIntervalSince1970 + 20 * 86400) * 1000),
                "accountUuid": uuid,
                "subscriptionType": "max",
            ],
            "mcpOAuth": ["server": mcp],
        ]
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func login(_ data: Data) -> [String: Any] {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["claudeAiOauth"] as? [String: Any] ?? [:]
    }

    private static func mcp(_ data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["mcpOAuth"] as? [String: Any])?["server"] as? String
    }

    private static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
}

/// Answers the Claude endpoints: the profile is unavailable (so accounts are matched offline), usage is empty,
/// and the token endpoint renews every refresh token except `dead-r`.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var spentRefreshTokens: [String] = []

    static func reset() { self.spentRefreshTokens = [] }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = self.request.url!
        var status = 200
        var body = Data("{}".utf8)
        if url.path == "/v1/oauth/token" {
            let form = Self.form(self.request)
            precondition(form["grant_type"] == "refresh_token" && form["client_id"] == ClaudeTokenRefresher.clientID)
            let token = form["refresh_token"] ?? ""
            Self.spentRefreshTokens.append(token)
            if token == "dead-r" {
                status = 400
                body = Data(#"{"error":"invalid_grant"}"#.utf8)
            } else {
                body = Data(#"{"access_token":"renewed-\#(token)","refresh_token":"next-\#(token)","expires_in":28800}"#.utf8)
            }
        } else if url.path == "/api/oauth/profile" {
            status = 401
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: body)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    private static func form(_ request: URLRequest) -> [String: String] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
        }
        var form: [String: String] = [:]
        for pair in String(decoding: data, as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            form[parts[0]] = parts[1].removingPercentEncoding
        }
        return form
    }
}
