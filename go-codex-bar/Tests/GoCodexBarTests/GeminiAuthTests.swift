import Darwin
import Foundation
import XCTest
@testable import GoCodexBar

@MainActor
final class GeminiAuthTests: XCTestCase {
    func testNativeProfileWrapperPreservesUnknownFieldsAndRejectsInvalidCredentials() throws {
        let profile = try self.profile("first@example.com")
        XCTAssertEqual(try GeminiCredentialProfile(nativeData: profile.nativeData).nativeData, profile.nativeData)
        XCTAssertEqual(profile.email, "first@example.com")
        for json in [#"{}"#, #"{"auth_method":"business"}"#,
                     #"{"auth_method":"consumer","id_token_email":"@invalid","token":{"access_token":"a","refresh_token":"r"}}"#] {
            XCTAssertThrowsError(try GeminiCredentialProfile(nativeData: Data(json.utf8)))
        }
    }

    func testSavedCopiesStaySeparateFromNativeLoginAndRemovalLeavesNativeIntact() throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let original = try self.profile("first@example.com")
        fake.setNative(original)
        try store.save(original)
        XCTAssertEqual(try store.savedProfiles().map(\.email), [original.email])
        try store.removeSaved(email: original.email)
        XCTAssertTrue(try store.savedProfiles().isEmpty)
        XCTAssertEqual(try store.current()?.nativeData, original.nativeData)
        XCTAssertTrue(fake.nativeWrites.isEmpty)
    }

    func testSuccessfulSwitchStopsBeforeWritingAndPreservesRefreshedOutgoingLogin() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let original = try self.profile("first@example.com")
        let refreshed = try self.profile("first@example.com", token: "refreshed")
        let target = try self.profile("second@example.com")
        fake.setNative(original)
        try store.save(target)
        var events: [String] = []
        try await GeminiAccountSwitcher.switchAccount(to: target.email, from: original.email, store: store, stop: {
            XCTAssertTrue(fake.nativeWrites.isEmpty)
            fake.setNative(refreshed)
            events.append("stop")
        }, launch: {
            XCTAssertEqual(try store.current()?.email, target.email)
            events.append("launch")
        }, verify: { email in
            XCTAssertEqual(email, target.email)
            events.append("verify")
        })
        XCTAssertEqual(events, ["stop", "launch", "verify"])
        XCTAssertEqual(try store.saved(email: original.email).nativeData, refreshed.nativeData)
        XCTAssertEqual(try store.current()?.email, target.email)
    }

    func testIdentityMismatchRestoresPreviousLoginBeforeReportingFailure() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let original = try self.profile("first@example.com")
        let target = try self.profile("second@example.com")
        fake.setNative(original)
        try store.save(target)
        var verified: [String] = []
        do {
            try await GeminiAccountSwitcher.switchAccount(to: target.email, from: original.email, store: store,
                stop: {}, launch: {}, verify: { email in
                    verified.append(email)
                    if email == target.email { throw GeminiAuthError.identityMismatch }
                })
            XCTFail("Expected rollback")
        } catch GeminiAuthError.restored {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try store.current()?.nativeData, original.nativeData)
        XCTAssertEqual(verified, [target.email, original.email])
        XCTAssertEqual(fake.nativeWrites, [target.email, original.email])
    }

    func testAnotherWriterIsNeverOverwrittenDuringRollback() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let original = try self.profile("first@example.com")
        let target = try self.profile("second@example.com")
        let external = try self.profile("external@example.com")
        fake.setNative(original)
        try store.save(target)
        do {
            try await GeminiAccountSwitcher.switchAccount(to: target.email, from: original.email, store: store,
                stop: {}, launch: {}, verify: { _ in
                    fake.setNative(external)
                    throw GeminiAuthError.identityMismatch
                })
            XCTFail("Expected concurrent login failure")
        } catch GeminiAuthError.loginChanged {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try store.current()?.nativeData, external.nativeData)
        XCTAssertEqual(fake.nativeWrites, [target.email])
    }

    func testQuitFailureDoesNotChangeNativeCredentials() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let original = try self.profile("first@example.com")
        let target = try self.profile("second@example.com")
        fake.setNative(original)
        try store.save(target)
        do {
            try await GeminiAccountSwitcher.switchAccount(to: target.email, from: original.email, store: store,
                stop: { throw GeminiAuthError.appDidNotQuit }, launch: { XCTFail("Must not launch") },
                verify: { _ in XCTFail("Must not verify") })
            XCTFail("Expected quit failure")
        } catch GeminiAuthError.appDidNotQuit {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try store.current()?.nativeData, original.nativeData)
        XCTAssertTrue(fake.nativeWrites.isEmpty)
    }

    func testActivationRefusesAConcurrentCredentialChange() throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let original = try self.profile("first@example.com")
        let target = try self.profile("second@example.com")
        fake.setNative(target)
        XCTAssertThrowsError(try store.activate(original, replacing: original))
        XCTAssertTrue(fake.nativeWrites.isEmpty)
    }

    func testSavedAccountCanBeRestoredWhileSignedOut() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let target = try self.profile("second@example.com")
        try store.save(target)
        try await GeminiAccountSwitcher.switchAccount(to: target.email, from: nil, store: store,
            stop: {}, launch: {}, verify: { XCTAssertEqual($0, target.email) })
        XCTAssertEqual(try store.current()?.nativeData, target.nativeData)
    }

    func testFailedSwitchWhileSignedOutRestoresSignedOutState() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        let target = try self.profile("second@example.com")
        try store.save(target)
        do {
            try await GeminiAccountSwitcher.switchAccount(to: target.email, from: nil, store: store,
                stop: {}, launch: {}, verify: { _ in throw GeminiAuthError.identityMismatch })
            XCTFail("Expected recovery")
        } catch GeminiAuthError.restored {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertNil(try store.current())
        XCTAssertEqual(try store.saved(email: target.email).nativeData, target.nativeData)
    }

    func testKeychainFailureIsNotTreatedAsSignedOut() {
        let store = GeminiAuthStore(keychain: ClaudeCodeKeychain { _, _ in .init(status: -25308, output: Data()) })
        XCTAssertThrowsError(try store.current())
        XCTAssertThrowsError(try store.savedProfiles())
    }

    func testNativeLoginUsesExplicitLoginEndpointAndVerifiesReturnedIdentity() async throws {
        let api = self.api(loginLoad: { request in
            XCTAssertEqual(request.url?.lastPathComponent, "Login")
            XCTAssertEqual(request.timeoutInterval, 120)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Bool], ["isGcpTos": false])
            return (Data(#"{"authResult":{"hasValidAuth":true}}"#.utf8), HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let email = try await api.login()
        XCTAssertEqual(email, "first@example.com")
    }

    func testNativeLoginRejectsIncompleteAuthorization() async {
        let api = self.api(loginLoad: { request in
            (Data(#"{"authResult":{"hasValidAuth":false}}"#.utf8), HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        do { _ = try await api.login(); XCTFail("Must reject unfinished login") }
        catch GeminiAuthError.loginFailed {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testSavedCardsDoNotClaimToBeActiveUntilDesktopIdentityMatches() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        try store.save(self.profile("second@example.com"))
        let model = AppModel(geminiAPI: self.api(), geminiAuthStore: store)
        await model.refreshGeminiAccounts()
        XCTAssertEqual(model.geminiAccounts.count, 2)
        XCTAssertEqual(model.geminiAccounts.first?.email, "first@example.com")
        XCTAssertEqual(model.geminiAccounts.first?.isActive, true)
        XCTAssertEqual(model.geminiAccounts.last?.email, "second@example.com")
        XCTAssertEqual(model.geminiAccounts.last?.isActive, false)
        XCTAssertEqual(model.geminiAccounts.last?.isSaved, true)
        XCTAssertEqual(model.geminiAccounts.last?.usageError, "Open this account to check usage.")
    }

    func testClosedAppFallsBackToGoogleWithTheAppsLoginBeforeTheSlowCLI() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        fake.setNative(try self.profile("first@example.com"))
        let processLists = ProcessListCount()
        let api = GeminiAPI(command: { _, _, _ in processLists.increment(); return Data() },
                            environment: ["ANTIGRAVITY_CLI_PATH": ""])
        let remote = GeminiRemoteUsage(load: { request in
            let body = switch request.url!.absoluteString {
            case let url where url.contains("oauth2"): #"{"access_token":"renewed","expires_in":3600}"#
            case let url where url.hasSuffix(":loadCodeAssist"): #"{"cloudaicompanionProject":"p"}"#
            default: #"{"groups":[{"displayName":"Gemini","buckets":[{"bucketId":"g","remainingFraction":0.3,"window":"5h"}]}]}"#
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, findSecrets: { ["secret"] })
        let model = AppModel(geminiAPI: api, geminiAuthStore: store, geminiRemoteUsage: remote)
        await model.refreshGeminiAccounts()
        let account = try XCTUnwrap(model.geminiAccounts.first)
        XCTAssertEqual(account.email, "first@example.com")
        XCTAssertEqual(account.source, GeminiRemoteUsage.source)
        XCTAssertTrue(account.isActive)
        XCTAssertEqual(account.windows.first?.remainingPercent, 30)
        XCTAssertNil(model.geminiError)
        XCTAssertEqual(processLists.value, 1, "The CLI check must not run once Google answered")
    }

    func testFailedFallbackReportsWhyRatherThanAskingToOpenTheApp() async throws {
        let fake = FakeGeminiKeychain()
        let store = self.store(fake)
        fake.setNative(try self.profile("first@example.com"))
        let api = GeminiAPI(command: { _, _, _ in Data() }, environment: ["ANTIGRAVITY_CLI_PATH": ""])
        let remote = GeminiRemoteUsage(load: { request in
            (Data(#"{"error":"invalid_grant"}"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }, findSecrets: { ["secret"] })
        let model = AppModel(geminiAPI: api, geminiAuthStore: store, geminiRemoteUsage: remote)
        await model.refreshGeminiAccounts()
        XCTAssertEqual(model.geminiError, GeminiRemoteUsageError.signInAgain.errorDescription)
    }

    func testOtherRunningSurfacesBlockChangingSharedCredentials() async {
        let uid = getuid()
        let api = GeminiAPI(command: { _, _, _ in Data("\(uid) 42 /usr/local/bin/agy".utf8) })
        do { try await api.requireNoOtherSessions(); XCTFail("Must protect other sessions") }
        catch GeminiAuthError.otherSessions {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testLiveNativeProfileMatchesDesktopWithoutModifyingLogin() async throws {
        guard ProcessInfo.processInfo.environment["GO_CODEX_BAR_TEST_LIVE_GEMINI"] == "1" else {
            throw XCTSkip("Opt-in native Keychain and app identity check")
        }
        let profile = try XCTUnwrap(GeminiAuthStore().current())
        let email = try await GeminiAPI().currentAccountEmail()
        XCTAssertEqual(profile.email, email)
    }

    private func api(loginLoad: @escaping GeminiAPI.Loader = { _ in
        XCTFail("Passive checks must never start login")
        throw GeminiAuthError.loginFailed
    }) -> GeminiAPI {
        let uid = getuid()
        return GeminiAPI(command: { executable, _, _ in
            if executable == "/usr/sbin/lsof" { return Data("n127.0.0.1:1234".utf8) }
            return Data("\(uid) 42 /Applications/Antigravity.app/bin/language_server --csrf_token local-token".utf8)
        }, load: { request in
            let body: String
            switch request.url?.lastPathComponent {
            case "GetAuthStatus": body = #"{"authResult":{"hasValidAuth":true}}"#
            case "GetUserStatus": body = #"{"userStatus":{"email":"first@example.com"}}"#
            case "RetrieveUserQuotaSummary":
                body = #"{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-weekly","remainingFraction":0.5}]}]}"#
            case "CancelLogin": body = "{}"
            default: throw GeminiUsageError.noQuota
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, environment: ["ANTIGRAVITY_CLI_PATH": ""], loginLoad: loginLoad)
    }

    private func store(_ fake: FakeGeminiKeychain) -> GeminiAuthStore {
        GeminiAuthStore(keychain: ClaudeCodeKeychain { fake.run($0, $1) })
    }

    private func profile(_ email: String, token: String = "access") throws -> GeminiCredentialProfile {
        let data = try JSONSerialization.data(withJSONObject: [
            "auth_method": "consumer", "id_token_email": email, "writer_id": "native-writer",
            "future_field": ["preserved": true],
            "token": ["access_token": token, "refresh_token": "refresh", "expiry": "2026-12-01T00:00:00Z"],
        ])
        return try GeminiCredentialProfile(nativeData: Data((GeminiCredentialProfile.wrapper + data.base64EncodedString()).utf8))
    }
}

private final class FakeGeminiKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var writes: [String] = []
    var nativeWrites: [String] { self.lock.withLock { self.writes } }

    func setNative(_ profile: GeminiCredentialProfile) {
        self.lock.withLock { self.values["gemini\nantigravity"] = profile.nativeData }
    }

    func run(_ arguments: [String], _ input: Data?) -> ClaudeCodeKeychain.CommandResult {
        self.lock.withLock {
            func value(_ flag: String) -> String {
                guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return "" }
                return arguments[index + 1]
            }
            let key = value("-s") + "\n" + value("-a")
            switch arguments.first {
            case "find-generic-password":
                return self.values[key].map { .init(status: 0, output: $0) } ?? .init(status: 44, output: Data())
            case "delete-generic-password":
                self.values.removeValue(forKey: key)
                return .init(status: 0, output: Data())
            case "dump-keychain":
                let dump = self.values.keys.map { key -> String in
                    let parts = key.split(separator: "\n")
                    return "keychain: login\nclass: \"genp\"\n\"svce\"<blob>=\"\(parts[0])\"\n\"acct\"<blob>=\"\(parts[1])\"\n"
                }.joined()
                return .init(status: 0, output: Data(dump.utf8))
            case "-i":
                let text = String(decoding: input ?? Data(), as: UTF8.self)
                let pattern = #"-a "([^"]+)" -s "([^"]+)" -X ([0-9a-f]+)"#
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
                    return .init(status: 1, output: Data())
                }
                let fields = (1...3).map { String(text[Range(match.range(at: $0), in: text)!]) }
                let bytes = Array(fields[2].utf8)
                let data = Data(stride(from: 0, to: bytes.count, by: 2).map {
                    UInt8(String(decoding: bytes[$0..<$0 + 2], as: UTF8.self), radix: 16)!
                })
                self.values[fields[1] + "\n" + fields[0]] = data
                if fields[1] == "gemini", let profile = try? GeminiCredentialProfile(nativeData: data) {
                    self.writes.append(profile.email)
                }
                return .init(status: 0, output: Data())
            default: return .init(status: 1, output: Data())
            }
        }
    }
}

private final class ProcessListCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { self.lock.withLock { self.count } }
    func increment() { self.lock.withLock { self.count += 1 } }
}
