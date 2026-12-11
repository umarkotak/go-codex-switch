import CryptoKit
import Foundation

enum ClaudeTokenRefreshError: LocalizedError, Equatable {
    case noRefreshToken
    /// The refresh token was used up or revoked. Only a new sign-in brings the account back.
    case invalidGrant
    case http(Int)
    case invalidResponse
    /// `claude` sessions started before a switch may still hold this login and renew it themselves.
    case heldByRunningClaude

    var errorDescription: String? {
        switch self {
        case .noRefreshToken, .invalidGrant:
            "This sign-in has expired. Sign in to this account with `claude /login`, then Save Current."
        case let .http(code): "Could not renew the Claude sign-in (HTTP \(code)). Will retry."
        case .invalidResponse: "Could not renew the Claude sign-in (invalid response). Will retry."
        case .heldByRunningClaude:
            "Older claude sessions may still renew this sign-in, so it is renewed after they exit."
        }
    }
}

struct ClaudeTokenResponse: Decodable, Sendable, Equatable {
    let accessToken: String
    let refreshToken: String?
    /// Seconds until the access token expires. Missing in the reply is treated as Claude Code's usual 8 hours, so
    /// renewed tokens are never thrown away (the old refresh token no longer works once the server answers).
    let expiresIn: Double?
    let refreshTokenExpiresIn: Double?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case refreshTokenExpiresIn = "refresh_token_expires_in"
    }
}

/// Renews a Claude Code login with its refresh token, the same way Claude Code does.
///
/// Every renewal replaces the refresh token, and the old one stops working. So a login must only be renewed by
/// whoever holds the single live copy of it: this app may renew a saved copy that no `claude` is using, never
/// one that a running `claude` might renew too.
struct ClaudeTokenRefresher: Sendable {
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    /// Claude Code's public OAuth client ID.
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    let session: URLSession

    init(session: URLSession = .withoutCookies) {
        self.session = session
    }

    func refresh(refreshToken: String?) async throws -> ClaudeTokenResponse {
        guard let refreshToken, !refreshToken.isEmpty else { throw ClaudeTokenRefreshError.noRefreshToken }
        var request = URLRequest(url: Self.tokenURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Self.formBody([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", Self.clientID),
        ])

        let (data, response) = try await self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClaudeTokenRefreshError.invalidResponse }
        guard http.statusCode == 200 else {
            if Self.isInvalidGrant(statusCode: http.statusCode, body: data) { throw ClaudeTokenRefreshError.invalidGrant }
            throw ClaudeTokenRefreshError.http(http.statusCode)
        }
        guard let token = try? JSONDecoder().decode(ClaudeTokenResponse.self, from: data),
              !token.accessToken.isEmpty
        else {
            throw ClaudeTokenRefreshError.invalidResponse
        }
        return token
    }

    static func isInvalidGrant(statusCode: Int, body: Data) -> Bool {
        (statusCode == 400 || statusCode == 401) && OAuthErrorBody.code(from: body) == "invalid_grant"
    }

    private static func formBody(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}

/// Edits Claude Code credential JSON while keeping every field this app does not manage (MCP sign-ins,
/// scopes, subscription details, and anything Claude Code adds later).
enum ClaudeCredentialsJSON {
    private static let loginKey = "claudeAiOauth"

    /// `data` with its Claude login renewed by `token`.
    static func applying(_ token: ClaudeTokenResponse, to data: Data, now: Date = Date()) throws -> Data {
        var root = try self.object(data)
        var login = root[self.loginKey] as? [String: Any] ?? [:]
        login["accessToken"] = token.accessToken
        if let refreshToken = token.refreshToken, !refreshToken.isEmpty {
            login["refreshToken"] = refreshToken
        }
        login["expiresAt"] = now.addingTimeInterval(token.expiresIn ?? 8 * 60 * 60).millisecondsSince1970
        if let refreshTokenExpiresIn = token.refreshTokenExpiresIn {
            login["refreshTokenExpiresAt"] = now.addingTimeInterval(refreshTokenExpiresIn).millisecondsSince1970
        }
        root[self.loginKey] = login
        return try self.encode(root)
    }

    /// `live` with only its Claude login replaced by the one in `account`. Everything else in `live`, such as the
    /// MCP server sign-ins Claude Code keeps next to the login, stays current instead of rolling back to the
    /// copy saved with `account`.
    static func swappingLogin(into live: Data, from account: Data) throws -> Data {
        var root = try self.object(live)
        guard let login = try self.object(account)[self.loginKey] else {
            throw ClaudeAuthStoreError.invalidCredentials
        }
        root[self.loginKey] = login
        return try self.encode(root)
    }

    static func fingerprint(_ token: String?) -> String? {
        guard let token, !token.isEmpty else { return nil }
        return Data(SHA256.hash(data: Data(token.utf8))).hexString
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeAuthStoreError.invalidCredentials
        }
        return object
    }

    private static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

}

enum ClaudeCodeProcesses {
    /// This user's running Claude Code processes, or `nil` when that could not be checked. Each may hold a login in
    /// memory and renew it later.
    static func runningPIDs() -> Set<Int32>? {
        guard let output = try? ProcessRunner.run("/bin/ps", ["-xo", "pid=,args="], timeout: 10), output.succeeded
        else { return nil }
        return self.claudeCodePIDs(psOutput: String(decoding: output.stdout, as: UTF8.self))
    }

    /// Matches the native `claude` binary (by name or under `…/claude/versions/`) and the npm package, which runs
    /// as `node …/@anthropic-ai/claude-code/cli.js`.
    static func claudeCodePIDs(psOutput: String) -> Set<Int32> {
        var pids = Set<Int32>()
        for line in psOutput.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard fields.count == 2, let pid = Int32(fields[0]) else { continue }
            let arguments = fields[1]
            let executable = arguments.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            if (executable as NSString).lastPathComponent == "claude"
                || executable.contains("/claude/versions/")
                || arguments.contains("@anthropic-ai/claude-code/")
            {
                pids.insert(pid)
            }
        }
        return pids
    }
}
