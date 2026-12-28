import CryptoKit
import Foundation

enum GeminiRemoteUsageError: LocalizedError, Equatable {
    case invalidLogin
    case signInAgain
    case unsupportedLogin
    case noOAuthClient
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidLogin: "Antigravity's saved login has no usable token. Open Antigravity and sign in again."
        case .signInAgain: "Antigravity's Google sign-in has expired or was revoked. Open Antigravity and sign in again."
        case .unsupportedLogin:
            "This Antigravity login cannot read quota while the app is closed. Open Antigravity and sign in again."
        case .noOAuthClient: "Could not find Antigravity's sign-in client. Install or update Antigravity."
        case let .http(status): "Google quota service returned HTTP \(status)."
        }
    }
}

/// The OAuth token inside Antigravity's native login (`{"token": {"access_token", "refresh_token", "expiry"}}`).
struct GeminiOAuthToken: Sendable, Equatable {
    let accessToken: String
    let refreshToken: String
    let expiry: Date?

    init(accessToken: String, refreshToken: String, expiry: Date?) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiry = expiry
    }

    init(nativeData: Data) throws {
        let text = String(decoding: nativeData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let json = text.hasPrefix(GeminiCredentialProfile.wrapper)
            ? Data(base64Encoded: String(text.dropFirst(GeminiCredentialProfile.wrapper.count))) : Data(text.utf8)
        guard let json, let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let token = root["token"] as? [String: Any],
              let access = token["access_token"] as? String, !access.isEmpty,
              let refresh = token["refresh_token"] as? String, !refresh.isEmpty
        else { throw GeminiRemoteUsageError.invalidLogin }
        self.init(accessToken: access, refreshToken: refresh, expiry: (token["expiry"] as? String).flatMap(Self.date))
    }

    /// Go writes RFC 3339 with up to nine fractional digits, which `ISO8601DateFormatter` does not read.
    static func date(_ value: String) -> Date? {
        let trimmed = value.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter.codexDate(from: trimmed)
    }
}

/// Reads quota straight from Google's Cloud Code service with Antigravity's own login, for when the app (and
/// with it the local language server) is not running.
///
/// Google keeps a refresh token valid when it is used, so renewing an access token here does not take the login
/// away from Antigravity. Renewed access tokens are kept in memory only; Antigravity's Keychain item is never
/// written.
actor GeminiRemoteUsage {
    typealias Loader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let source = "Antigravity closed"
    /// The client Antigravity and `agy` sign personal Google accounts in with. Its secret ships inside the app.
    static let consumerClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let cloudCode = "https://cloudcode-pa.googleapis.com/v1internal"
    private static let summaryURLs = [
        "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
    ]
    private static let metadata = ["ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"]
    static let minimumHubVersion = "2.38.0"
    /// Cloud Code serves full Gemini + 3P quota summaries only to recent Antigravity Hub client versions.
    private static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "amd64"
        #endif
    }

    static func userAgent(hubVersion: String?) -> String {
        let version = Self.resolvedHubVersion(hubVersion)
        return "antigravity/hub/\(version) darwin/\(Self.architecture)"
    }

    static func resolvedHubVersion(_ installedVersion: String?) -> String {
        guard let installedVersion,
              let parsed = Self.semver(installedVersion),
              let minimum = Self.semver(Self.minimumHubVersion),
              !parsed.lexicographicallyPrecedes(minimum)
        else { return Self.minimumHubVersion }
        return installedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func semver(_ value: String) -> [Int]? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else { return nil }
        return trimmed.split(separator: ".").compactMap { Int($0) }
    }

    private let load: Loader
    private let findSecrets: @Sendable () -> [String]
    private let hubVersion: String
    private var secrets: [String]?
    private var workingSecret: String?
    /// Renewed access tokens by refresh-token fingerprint.
    private var renewed: [String: (token: String, expiry: Date)] = [:]

    init(load: @escaping Loader = { try await URLSession.withoutCookies.data(for: $0) },
         findSecrets: @escaping @Sendable () -> [String] = { GeminiOAuthClient.installedSecrets() },
         hubVersion: String? = GeminiOAuthClient.installedHubVersion())
    {
        self.load = load
        self.findSecrets = findSecrets
        self.hubVersion = Self.resolvedHubVersion(hubVersion)
    }

    func usage(for profile: GeminiCredentialProfile, now: Date = Date()) async throws -> GeminiAccountSnapshot {
        let token = try GeminiOAuthToken(nativeData: profile.nativeData)
        var access = try await self.accessToken(for: token, now: now)
        let assist: [String: Any]
        do {
            assist = try await self.post("\(Self.cloudCode):loadCodeAssist", ["metadata": Self.metadata], access: access)
        } catch GeminiRemoteUsageError.http(401) {
            // The stored expiry can be wrong (clock change, early revocation of the access token).
            access = try await self.accessToken(for: token, now: now, force: true)
            assist = try await self.post("\(Self.cloudCode):loadCodeAssist", ["metadata": Self.metadata], access: access)
        }
        let project = Self.project(in: assist)
        if project == nil, assist["currentTier"] == nil,
           (assist["ineligibleTiers"] as? [[String: Any]])?.contains(where: {
               $0["reasonCode"] as? String == "GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT"
           }) == true
        {
            // Quota calls would answer with a placeholder that shows every bucket at 100%.
            throw GeminiRemoteUsageError.unsupportedLogin
        }
        let body: [String: Any] = project.map { ["project": $0] } ?? [:]
        var windows: [GeminiUsageWindow] = []
        for url in Self.summaryURLs {
            try Task.checkCancellation()
            guard let summary = try? await self.postData(url, body, access: access, timeout: 8),
                  let parsed = try? GeminiUsageParser.parse(summary, source: Self.source)
            else { continue }
            if parsed.windows.contains(where: { $0.title.hasPrefix("Gemini") }) {
                windows = parsed.windows
                break
            }
            if windows.isEmpty { windows = parsed.windows }
        }
        try Task.checkCancellation()
        // If the remote summary omits Gemini (e.g. older tier shape), per-model quota fills it in.
        if !windows.contains(where: { $0.title.hasPrefix("Gemini") }) {
            do {
                let models = try await self.modelWindows(body: body, access: access)
                windows = models.filter { model in !windows.contains { $0.title.hasPrefix(model.id) } } + windows
            } catch is CancellationError { throw CancellationError() }
            catch { if windows.isEmpty { throw error } }
        }
        return GeminiAccountSnapshot(
            id: profile.email, email: profile.email, plan: Self.plan(in: assist), source: Self.source,
            windows: windows, updatedAt: now)
    }

    // MARK: - Access token

    private func accessToken(for token: GeminiOAuthToken, now: Date, force: Bool = false) async throws -> String {
        if !force, let expiry = token.expiry, expiry > now.addingTimeInterval(60) { return token.accessToken }
        let key = Data(SHA256.hash(data: Data(token.refreshToken.utf8))).hexString
        if !force, let cached = self.renewed[key], cached.expiry > now.addingTimeInterval(60) { return cached.token }
        let hadCachedSecrets = self.secrets != nil
        for attempt in 0..<2 {
            if self.secrets == nil {
                let find = self.findSecrets
                self.secrets = await Task.detached { find() }.value
            }
            let candidates = (self.workingSecret.map { [$0] } ?? [])
                + (self.secrets ?? []).filter { $0 != self.workingSecret }
            guard !candidates.isEmpty else { throw GeminiRemoteUsageError.noOAuthClient }
            for secret in candidates {
                var request = URLRequest(url: Self.tokenURL, timeoutInterval: 10)
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.httpBody = FormBody.encode([
                    ("client_id", Self.consumerClientID), ("client_secret", secret),
                    ("refresh_token", token.refreshToken), ("grant_type", "refresh_token"),
                ])
                let (data, response) = try await self.load(request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 {
                    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let access = root["access_token"] as? String, !access.isEmpty
                    else { throw GeminiRemoteUsageError.http(status) }
                    let lifetime = (root["expires_in"] as? NSNumber)?.doubleValue ?? 3600
                    self.workingSecret = secret
                    self.renewed[key] = (access, now.addingTimeInterval(lifetime))
                    return access
                }
                switch OAuthErrorBody.code(from: data) {
                // The app ships several clients; only the consumer client's secret is accepted.
                case "invalid_client", "unauthorized_client": continue
                case "invalid_grant": throw GeminiRemoteUsageError.signInAgain
                default: throw GeminiRemoteUsageError.http(status)
                }
            }
            // If Antigravity updated while this app stayed open, re-scan installed secrets once immediately.
            if attempt == 0 && (hadCachedSecrets || self.workingSecret != nil) {
                self.workingSecret = nil
                self.secrets = nil
                continue
            }
            break
        }
        throw GeminiRemoteUsageError.noOAuthClient
    }

    // MARK: - Quota

    /// Per-model quota, for accounts whose summary is unavailable.
    private func modelWindows(body: [String: Any], access: String) async throws -> [GeminiUsageWindow] {
        let available = try await self.post("\(Self.cloudCode):fetchAvailableModels", body, access: access)
        var configs = ((available["models"] as? [String: Any]) ?? [:]).compactMap { id, value -> [String: Any]? in
            guard let model = value as? [String: Any], let quota = model["quotaInfo"] else { return nil }
            return ["label": model["displayName"] ?? model["label"] ?? id, "modelOrAlias": ["model": id],
                    "quotaInfo": quota]
        }
        let fractions = configs.compactMap { ($0["quotaInfo"] as? [String: Any])?["remainingFraction"] as? Double }
        if !fractions.isEmpty, fractions.allSatisfy({ $0 >= 0.999 }) {
            // A full report can be a placeholder; per-user buckets confirm it.
            let quota = try await self.post("\(Self.cloudCode):retrieveUserQuota", body, access: access)
            configs = (quota["buckets"] as? [[String: Any]] ?? []).compactMap { bucket in
                guard let id = bucket["modelId"] as? String, bucket["remainingFraction"] != nil else { return nil }
                return ["label": id, "modelOrAlias": ["model": id], "quotaInfo": bucket]
            }
        }
        let data = try JSONSerialization.data(withJSONObject: ["clientModelConfigs": configs])
        return try GeminiUsageParser.parse(data, source: Self.source).windows
    }

    private static func project(in assist: [String: Any]) -> String? {
        let value = assist["cloudaicompanionProject"]
        let project = value as? String ?? (value as? [String: Any]).flatMap { $0["id"] as? String ?? $0["projectId"] as? String }
        return project?.isEmpty == false ? project : nil
    }

    private static func plan(in assist: [String: Any]) -> String? {
        func name(_ key: String) -> String? {
            ((assist[key] as? [String: Any])?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        if let paid = assist["paidTier"] as? [String: Any], paid["name"] != nil || paid["id"] != nil {
            return name("paidTier") ?? "Paid"
        }
        if let plan = (assist["planInfo"] as? [String: Any])?["planType"] as? String, !plan.isEmpty { return plan }
        return switch (assist["currentTier"] as? [String: Any])?["id"] as? String {
        case "standard-tier": "Paid"
        case "free-tier": "Free"
        case "legacy-tier": "Legacy"
        default: name("currentTier")
        }
    }

    private func post(_ url: String, _ body: [String: Any], access: String) async throws -> [String: Any] {
        let data = try await self.postData(url, body, access: access, timeout: 10)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GeminiUsageError.noQuota
        }
        return root
    }

    private func postData(_ url: String, _ body: [String: Any], access: String, timeout: TimeInterval) async throws
        -> Data
    {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent(hubVersion: self.hubVersion), forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await self.load(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw GeminiRemoteUsageError.http(status) }
        guard data.count <= 1_048_576 else { throw GeminiUsageError.outputLimit }
        return data
    }
}

/// Finds the OAuth client secrets bundled in the installed Antigravity app. They are public installed-app
/// secrets, the same for every user, not account credentials.
enum GeminiOAuthClient {
    static let bundleIdentifiers: Set<String> = ["com.google.antigravity", "com.google.antigravity-ide"]
    private static let artifacts = [
        "Contents/Resources/bin/language_server",
        "Contents/Resources/bin/language_server_macos",
        "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
        "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
        "Contents/Resources/app/out/main.js",
    ]

    static func installedApps() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        return roots.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "app" && Bundle(url: $0).flatMap(\.bundleIdentifier)
                    .map(self.bundleIdentifiers.contains) == true }
        }
    }

    static func installedHubVersion() -> String? {
        for app in self.installedApps() {
            if let version = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
               !version.isEmpty
            {
                return version
            }
        }
        return nil
    }

    static func installedSecrets(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        if let secret = environment["ANTIGRAVITY_OAUTH_CLIENT_SECRET"], !secret.isEmpty { return [secret] }
        let apps = self.installedApps()
        var found: [String] = []
        for app in apps {
            for artifact in self.artifacts {
                guard let data = try? Data(contentsOf: app.appendingPathComponent(artifact), options: .alwaysMapped)
                else { continue }
                for secret in self.secrets(in: data) where !found.contains(secret) { found.append(secret) }
            }
        }
        return found
    }

    /// Every distinct `GOCSPX-` secret in `data`, in file order.
    static func secrets(in data: Data) -> [String] {
        let marker = Data("GOCSPX-".utf8)
        let length = 28
        var found: [String] = []
        var search = data.startIndex..<data.endIndex
        while let match = data.range(of: marker, in: search) {
            search = match.upperBound..<data.endIndex
            let end = match.upperBound + length
            guard end <= data.endIndex else { break }
            let tail = data[match.upperBound..<end]
            guard tail.allSatisfy({ byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
            }) else { continue }
            let secret = "GOCSPX-" + String(decoding: tail, as: UTF8.self)
            if !found.contains(secret) { found.append(secret) }
        }
        return found
    }
}
