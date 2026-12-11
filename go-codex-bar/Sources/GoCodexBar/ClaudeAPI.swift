import Foundation

enum ClaudeAPIError: LocalizedError {
    case unauthorized
    case rateLimited
    case server(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .unauthorized: "Claude authentication expired. Run `claude` to sign in again."
        case .rateLimited: "Claude quota endpoint is rate limited. Try again in a few minutes."
        case let .server(code): "Claude API returned HTTP \(code)."
        case .invalidResponse: "Claude API returned an invalid response."
        }
    }
}

struct ClaudeAPI: Sendable {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    let session: URLSession

    init(session: URLSession = .withoutCookies) {
        self.session = session
    }

    func fetchUsage(credentials: ClaudeOAuthCredentials) async throws -> ClaudeUsageResponse {
        try await self.get(Self.usageURL, credentials: credentials, includesBeta: true)
    }

    func fetchEmail(credentials: ClaudeOAuthCredentials) async throws -> String? {
        let profile: ClaudeProfileResponse = try await self.get(Self.profileURL, credentials: credentials, includesBeta: false)
        return profile.account?.emailAddress ?? profile.emailAddress ?? profile.email
    }

    private func get<Response: Decodable>(
        _ url: URL,
        credentials: ClaudeOAuthCredentials,
        includesBeta: Bool) async throws -> Response
    {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if includesBeta {
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            request.setValue("claude-code/2.1.0", forHTTPHeaderField: "User-Agent")
        }

        let (data, response) = try await self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClaudeAPIError.invalidResponse }
        switch http.statusCode {
        case 200..<300:
            guard let value = try? JSONDecoder().decode(Response.self, from: data) else {
                throw ClaudeAPIError.invalidResponse
            }
            return value
        case 401: throw ClaudeAPIError.unauthorized
        case 429: throw ClaudeAPIError.rateLimited
        default: throw ClaudeAPIError.server(http.statusCode)
        }
    }
}

private struct ClaudeProfileResponse: Decodable {
    let account: Account?
    let emailAddress: String?
    let email: String?

    struct Account: Decodable {
        let emailAddress: String?

        enum CodingKeys: String, CodingKey {
            case emailAddress
            case email
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.emailAddress = try container.decodeIfPresent(String.self, forKey: .emailAddress)
                ?? container.decodeIfPresent(String.self, forKey: .email)
        }
    }

    enum CodingKeys: String, CodingKey {
        case account
        case emailAddress
        case email
    }
}
