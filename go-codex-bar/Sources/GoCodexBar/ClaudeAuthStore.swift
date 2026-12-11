import Foundation

enum ClaudeAuthStoreError: LocalizedError {
    case invalidCredentials
    case accountNotFound(String)
    case noSavedAccounts
    case unusableEmail(String)
    /// The Keychain did not hold the login after writing it.
    case keychainNotUpdated

    var errorDescription: String? {
        switch self {
        case .invalidCredentials:
            "Claude Code credentials are invalid. Run `claude` to sign in again."
        case let .accountNotFound(email):
            "The saved Claude account \(email) was not found."
        case .noSavedAccounts:
            "No saved Claude accounts were found."
        case let .unusableEmail(email):
            "The Claude account email \"\(email)\" cannot be used as a file name."
        case .keychainNotUpdated:
            "The Claude Code login was not stored in the Keychain. The current login was left as it is."
        }
    }
}

/// A Claude Code login that is signed in right now (as opposed to a saved copy).
struct LiveClaudeLogin: Sendable {
    enum Source: Sendable, Equatable {
        case file(URL)
        case keychain(ClaudeCodeKeychain.Item)
    }

    let source: Source
    let credentials: ClaudeOAuthCredentials
    let data: Data
    /// The login a plain `claude` uses. Others belong to a custom `CLAUDE_CONFIG_DIR`.
    let isDefault: Bool

    var label: String {
        switch self.source {
        case .file: "Signed in (credentials file)"
        case let .keychain(item) where item.isDefault: "Signed in (Keychain)"
        case let .keychain(item):
            "Signed in (Keychain\(item.service.dropFirst(ClaudeCodeKeychain.servicePrefix.count)), custom CLAUDE_CONFIG_DIR)"
        }
    }
}

struct ClaudeAuthStore: Sendable {
    let homeURL: URL
    let environment: [String: String]
    /// `nil` disables Keychain lookups (tests).
    let keychain: ClaudeCodeKeychain?

    init(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        keychain: ClaudeCodeKeychain? = ClaudeCodeKeychain())
    {
        self.homeURL = homeURL
        self.environment = environment
        self.keychain = keychain
    }

    var credentialsURL: URL {
        let directory: String? = if let secureStorage = self.environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] {
            secureStorage.isEmpty ? nil : secureStorage
        } else {
            self.environment["CLAUDE_CONFIG_DIR"]
        }

        if let directory, !directory.isEmpty {
            return URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent(".credentials.json")
        }
        return self.homeURL
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent(".credentials.json")
    }

    var savedDirectory: URL {
        self.homeURL
            .appendingPathComponent(".go-codex-switch", isDirectory: true)
            .appendingPathComponent("claude", isDirectory: true)
    }

    func currentCredentials() throws -> ClaudeOAuthCredentials? {
        try self.currentLogin()?.credentials
    }

    /// The login a plain `claude` uses: the credentials file when present, otherwise the default Keychain item.
    func currentLogin() throws -> LiveClaudeLogin? {
        try self.currentLogin(keychainItems: self.keychain?.items() ?? [])
    }

    /// `keychainItems` is one `security dump-keychain` listing, shared by callers that need it more than once.
    private func currentLogin(keychainItems: [ClaudeCodeKeychain.Item]) throws -> LiveClaudeLogin? {
        if FileManager.default.fileExists(atPath: self.credentialsURL.path) {
            let (credentials, data) = try self.readCredentials(at: self.credentialsURL)
            return LiveClaudeLogin(source: .file(self.credentialsURL), credentials: credentials, data: data, isDefault: true)
        }
        guard let keychain else { return nil }
        let item = keychainItems.first(where: \.isDefault)
            ?? ClaudeCodeKeychain.Item(service: ClaudeCodeKeychain.servicePrefix, account: nil)
        guard let data = keychain.read(item) else { return nil }
        return LiveClaudeLogin(source: .keychain(item), credentials: try Self.decode(data), data: data, isDefault: true)
    }

    /// Every signed-in Claude Code login: the current one first, then any custom `CLAUDE_CONFIG_DIR` logins
    /// kept in the Keychain. Unreadable entries are skipped.
    func liveLogins() -> [LiveClaudeLogin] {
        let items = self.keychain?.items() ?? []
        var logins: [LiveClaudeLogin] = []
        if let current = try? self.currentLogin(keychainItems: items) {
            logins.append(current)
        }
        guard let keychain else { return logins }
        for item in items where !logins.contains(where: { $0.source == .keychain(item) }) {
            // With a credentials file, the default Keychain item is not what `claude` uses; skip it.
            if item.isDefault, !logins.isEmpty { continue }
            guard let data = keychain.read(item), let credentials = try? Self.decode(data) else { continue }
            logins.append(LiveClaudeLogin(source: .keychain(item), credentials: credentials, data: data, isDefault: false))
        }
        return logins
    }

    func savedData(email: String) -> Data? {
        (try? self.savedURL(for: email)).flatMap { try? Data(contentsOf: $0) }
    }

    func listAccounts() throws -> [StoredClaudeAccount] {
        guard FileManager.default.fileExists(atPath: self.savedDirectory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(
            at: self.savedDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        var accounts: [StoredClaudeAccount] = []
        for url in urls {
            let suffix = ".credentials.json"
            guard url.lastPathComponent.hasSuffix(suffix) else { continue }
            let email = String(url.lastPathComponent.dropLast(suffix.count))
            guard let (credentials, data) = try? self.readCredentials(at: url) else { continue }
            accounts.append(StoredClaudeAccount(email: email, credentials: credentials, data: data))
        }
        return accounts.sorted { $0.email < $1.email }
    }

    func saveCurrent(email: String) throws {
        guard let data = try self.currentLogin()?.data else { throw ClaudeAuthStoreError.invalidCredentials }
        try self.save(data, email: email)
    }

    func save(_ data: Data, email: String) throws {
        _ = try Self.decode(data)
        try SecureFile.write(data, to: self.savedURL(for: email))
    }

    /// Makes the Claude login in `data` the one a plain `claude` uses, in the same place Claude Code keeps it now.
    /// Only the login is swapped: other state in that place (such as MCP server sign-ins) is kept as it is.
    func activate(_ data: Data) throws {
        try self.activate(data, replacing: try? self.currentLogin())
    }

    /// `current` is the signed-in login the caller just read, so it is not read again.
    func activate(_ data: Data, replacing current: LiveClaudeLogin?) throws {
        _ = try Self.decode(data)
        guard let current else {
            try self.writeLive(data, to: .file(self.credentialsURL))
            return
        }
        let merged = (try? ClaudeCredentialsJSON.swappingLogin(into: current.data, from: data)) ?? data
        try self.writeLive(merged, to: current.source)
    }

    /// Replaces a signed-in login where it lives (credentials file or Keychain item).
    func writeLive(_ data: Data, to source: LiveClaudeLogin.Source) throws {
        let expected = try Self.decode(data).accessToken
        switch source {
        case let .keychain(item):
            guard let keychain else { throw ClaudeAuthStoreError.keychainNotUpdated }
            try keychain.write(data, to: item)
            guard let written = keychain.read(item), (try? Self.decode(written))?.accessToken == expected else {
                throw ClaudeAuthStoreError.keychainNotUpdated
            }
        case let .file(url):
            try SecureFile.write(data, to: url)
        }
    }

    static func decode(_ data: Data) throws -> ClaudeOAuthCredentials {
        guard let file = try? JSONDecoder().decode(ClaudeCredentialsFile.self, from: data),
              let credentials = file.claudeAiOauth,
              !credentials.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ClaudeAuthStoreError.invalidCredentials
        }
        return credentials
    }

    private func readCredentials(at url: URL) throws -> (credentials: ClaudeOAuthCredentials, data: Data) {
        let data = try Data(contentsOf: url)
        return (try Self.decode(data), data)
    }

    func removeSavedAccount(email: String) throws {
        try FileManager.default.removeItem(at: try self.savedURL(for: email))
    }

    private func savedURL(for email: String) throws -> URL {
        guard SecureFile.isSafeFileName(email) else { throw ClaudeAuthStoreError.unusableEmail(email) }
        return self.savedDirectory.appendingPathComponent(email + ".credentials.json")
    }
}
