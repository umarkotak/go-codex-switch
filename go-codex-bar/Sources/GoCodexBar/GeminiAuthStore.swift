import Foundation

enum GeminiAuthError: LocalizedError {
    case invalidProfile
    case accountMissing
    case keychain(Int32)
    case identityMismatch
    case appDidNotQuit
    case appDidNotStart
    case loginFailed
    case loginChanged
    case restored
    case recoveryFailed
    case otherSessions

    var errorDescription: String? {
        switch self {
        case .invalidProfile: "Antigravity's saved login format is unsupported. Sign in with a personal Google account first."
        case .accountMissing: "The saved Gemini account was not found."
        case let .keychain(status): "Could not access the Gemini account in Keychain (status \(status))."
        case .identityMismatch: "Antigravity's account did not match the selected Google account."
        case .appDidNotQuit: "Antigravity did not quit. Quit it manually before switching accounts."
        case .appDidNotStart: "Antigravity did not start. Open it manually, then refresh."
        case .loginFailed: "Google sign-in did not complete. Finish sign-in in Antigravity and save the current account."
        case .loginChanged: "Antigravity's login changed elsewhere. Its current credentials were left in place."
        case .restored: "The Gemini switch could not be verified. The previous sign-in state was restored."
        case .recoveryFailed: "The Gemini switch failed and automatic recovery could not finish. Your saved accounts are still in Keychain; reopen Antigravity and select the previous account."
        case .otherSessions: "Quit running agy and Antigravity IDE sessions before changing the shared Gemini login."
        }
    }
}

/// Preserves the native Go keyring wrapper and every field, including fields added by newer app versions.
struct GeminiCredentialProfile: Sendable {
    static let wrapper = "go-keyring-base64:"
    let nativeData: Data
    let email: String

    init(nativeData: Data) throws {
        let text = String(decoding: nativeData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let json: Data
        if text.hasPrefix(Self.wrapper) {
            guard let decoded = Data(base64Encoded: String(text.dropFirst(Self.wrapper.count))) else {
                throw GeminiAuthError.invalidProfile
            }
            json = decoded
        } else { json = Data(text.utf8) }
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              root["auth_method"] as? String == "consumer",
              let token = root["token"] as? [String: Any],
              let access = token["access_token"] as? String, !access.isEmpty,
              let refresh = token["refresh_token"] as? String, !refresh.isEmpty,
              let email = root["id_token_email"] as? String,
              email.split(separator: "@", omittingEmptySubsequences: false).count == 2,
              !email.hasPrefix("@"), !email.hasSuffix("@"),
              email.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { throw GeminiAuthError.invalidProfile }
        self.nativeData = Data(text.utf8)
        self.email = email.lowercased()
    }
}

struct GeminiAuthStore: Sendable {
    static let nativeItem = ClaudeCodeKeychain.Item(service: "gemini", account: "antigravity")
    static let savedService = "Go Codex Bar Gemini Account"
    let keychain: ClaudeCodeKeychain

    init(keychain: ClaudeCodeKeychain = ClaudeCodeKeychain()) { self.keychain = keychain }

    func current() throws -> GeminiCredentialProfile? {
        let result = self.keychain.run(
            ["find-generic-password", "-s", Self.nativeItem.service, "-a", "antigravity", "-w"], nil)
        if result.status == 44 { return nil }
        guard result.status == 0 else { throw GeminiAuthError.keychain(result.status) }
        return try GeminiCredentialProfile(nativeData: result.output)
    }

    func savedProfiles() throws -> [GeminiCredentialProfile] {
        let result = self.keychain.run(["dump-keychain"], nil)
        guard result.status == 0 else { throw GeminiAuthError.keychain(result.status) }
        let items = ClaudeCodeKeychain.parseItems(String(decoding: result.output, as: UTF8.self), servicePrefix: Self.savedService)
        return try items.filter { $0.service == Self.savedService }.map { item in
            guard let data = self.keychain.read(item) else { throw GeminiAuthError.keychain(-1) }
            let profile = try GeminiCredentialProfile(nativeData: data)
            guard profile.email == item.account?.lowercased() else { throw GeminiAuthError.identityMismatch }
            return profile
        }.sorted { $0.email < $1.email }
    }

    func saved(email: String) throws -> GeminiCredentialProfile {
        guard let data = self.keychain.read(self.item(email)) else { throw GeminiAuthError.accountMissing }
        let profile = try GeminiCredentialProfile(nativeData: data)
        guard profile.email == email.lowercased() else { throw GeminiAuthError.identityMismatch }
        return profile
    }

    func save(_ profile: GeminiCredentialProfile) throws {
        try self.keychain.write(profile.nativeData, to: self.item(profile.email))
    }

    func activate(_ profile: GeminiCredentialProfile?, replacing expected: GeminiCredentialProfile?) throws {
        guard try self.current()?.nativeData == expected?.nativeData else { throw GeminiAuthError.loginChanged }
        if let profile {
            try self.keychain.write(profile.nativeData, to: Self.nativeItem)
        } else {
            let result = self.keychain.run(["delete-generic-password", "-s", "gemini", "-a", "antigravity"], nil)
            guard result.status == 0 || result.status == 44 else { throw GeminiAuthError.keychain(result.status) }
        }
        guard try self.current()?.nativeData == profile?.nativeData else { throw GeminiAuthError.loginChanged }
    }

    func removeSaved(email: String) throws {
        let result = self.keychain.run(
            ["delete-generic-password", "-s", Self.savedService, "-a", email.lowercased()], nil)
        guard result.status == 0 || result.status == 44 else { throw GeminiAuthError.keychain(result.status) }
    }

    private func item(_ email: String) -> ClaudeCodeKeychain.Item {
        .init(service: Self.savedService, account: email.lowercased())
    }
}
