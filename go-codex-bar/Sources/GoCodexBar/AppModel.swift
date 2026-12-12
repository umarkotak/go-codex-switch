import AppKit
import Foundation

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var accounts: [AccountSnapshot] = []
    @Published private(set) var claudeAccounts: [ClaudeAccountSnapshot] = []
    @Published private(set) var claudeRecommendedEmail: String?
    /// Claude desktop app accounts, one per profile folder. Kept separate from Claude Code accounts.
    @Published private(set) var claudeDesktopAccounts: [ClaudeAccountSnapshot] = []
    @Published private(set) var claudeDesktopRecommendedEmail: String?
    @Published private(set) var claudeDesktopError: String?
    @Published private(set) var geminiAccounts: [GeminiAccountSnapshot] = []
    @Published private(set) var geminiError: String?
    @Published private(set) var isRefreshingGemini = false
    @Published private(set) var busyGeminiEmail: String?
    @Published private(set) var isAddingGeminiAccount = false
    @Published private(set) var recommendedEmail: String?
    @Published private(set) var codexResetStatus: CodexResetsResponse?
    @Published private(set) var codexResetStatusError: CodexResetStatusError?
    /// Codex accounts are being refreshed.
    @Published private(set) var isRefreshing = false
    @Published private(set) var isRefreshingClaude = false
    @Published private(set) var isRefreshingClaudeDesktop = false
    @Published private(set) var isRefreshingExpired = false
    @Published private(set) var refreshingEmail: String?
    @Published private(set) var refreshingClaudeEmail: String?
    @Published private(set) var refreshingClaudeDesktopEmail: String?
    @Published private(set) var busyEmail: String?
    @Published private(set) var busyClaudeEmail: String?
    @Published private(set) var busyClaudeDesktopEmail: String?
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    private let authStore: AuthStore
    private let api: CodexAPI
    private let claudeAuthStore: ClaudeAuthStore
    private let claudeAPI: ClaudeAPI
    private let claudeTokenRefresher: ClaudeTokenRefresher
    private let claudeDesktopProfiles: ClaudeDesktopProfileStore
    private let claudeDesktopLauncher: ClaudeDesktopLauncher
    private let claudeWebAPI: ClaudeWebAPI
    private let codexResetsAPI: CodexResetsAPI
    private let geminiAPI: GeminiAPI
    private let geminiAuthStore: GeminiAuthStore
    private let geminiRemoteUsage: GeminiRemoteUsage
    private var geminiLoginTask: Task<Void, Never>?

    private let codexRefresh = SerialRefresh()
    private let claudeRefresh = SerialRefresh()
    private let claudeDesktopRefresh = SerialRefresh()
    private var lastAutomaticRefresh: Date?

    private var claudeDesktopProfileByEmail: [String: ClaudeDesktopProfile] = [:]
    private static let hiddenClaudeProfilesKey = "hiddenClaudeDesktopProfiles"
    @Published private(set) var hiddenClaudeProfiles =
        UserDefaults.standard.stringArray(forKey: hiddenClaudeProfilesKey) ?? []

    /// Signed-in Claude Code logins by email, so switching to one without a saved copy still works.
    private var claudeLiveDataByEmail: [String: Data] = [:]
    /// Account emails already looked up, by Claude account ID, so each refresh does not ask again.
    private var claudeEmailByAccountUUID: [String: String] = [:]
    /// Held while signed-in Claude Code logins are read and replaced (renewal, switch), so those never interleave.
    private let claudeLoginLock = AsyncLock()
    /// Renewals by the fingerprint of the refresh token they spend. A finished renewal stays here, so a caller
    /// still holding the old token gets the renewed login instead of spending that token a second time.
    private var claudeRenewals: [String: Task<Data, Error>] = [:]
    /// Refresh tokens the server rejected for good. Retrying them cannot work.
    private var claudeDeadRefreshTokens: Set<String> = []
    /// Recent renewal failures that may pass, so opening the menu does not retry every time.
    private var claudeRenewalFailures: [String: (at: Date, error: Error)] = [:]

    init(
        authStore: AuthStore = AuthStore(),
        api: CodexAPI = CodexAPI(),
        claudeAuthStore: ClaudeAuthStore = ClaudeAuthStore(),
        claudeAPI: ClaudeAPI = ClaudeAPI(),
        claudeDesktopProfiles: ClaudeDesktopProfileStore = ClaudeDesktopProfileStore(),
        claudeDesktopLauncher: ClaudeDesktopLauncher = ClaudeDesktopLauncher(),
        claudeWebAPI: ClaudeWebAPI = ClaudeWebAPI(),
        codexResetsAPI: CodexResetsAPI = CodexResetsAPI(),
        geminiAPI: GeminiAPI = GeminiAPI(),
        geminiAuthStore: GeminiAuthStore = GeminiAuthStore(),
        geminiRemoteUsage: GeminiRemoteUsage = GeminiRemoteUsage(),
        claudeTokenRefresher: ClaudeTokenRefresher = ClaudeTokenRefresher())
    {
        self.authStore = authStore
        self.api = api
        self.claudeAuthStore = claudeAuthStore
        self.claudeAPI = claudeAPI
        self.claudeTokenRefresher = claudeTokenRefresher
        self.claudeDesktopProfiles = claudeDesktopProfiles
        self.claudeDesktopLauncher = claudeDesktopLauncher
        self.claudeWebAPI = claudeWebAPI
        self.codexResetsAPI = codexResetsAPI
        self.geminiAPI = geminiAPI
        self.geminiAuthStore = geminiAuthStore
        self.geminiRemoteUsage = geminiRemoteUsage
    }

    var activeEmail: String? { self.accounts.first(where: \.isActive)?.email }
    var activeClaudeEmail: String? { self.claudeAccounts.first(where: \.isActive)?.email }

    var isRefreshingAny: Bool {
        self.isRefreshing || self.isRefreshingClaude || self.isRefreshingClaudeDesktop || self.isRefreshingGemini
    }

    var menuBarIcon: String {
        if self.isRefreshing { return "arrow.triangle.2.circlepath" }
        // Accounts whose usage has not loaded are not counted as low.
        if self.accounts.contains(where: { ($0.primaryWindow?.remainingPercent).map { $0 < 10 } ?? false }) {
            return "bolt.trianglebadge.exclamationmark.fill"
        }
        return "bolt.horizontal.circle.fill"
    }

    // MARK: - Refresh

    /// Refreshes every provider at once.
    func refresh() async {
        self.lastAutomaticRefresh = Date()
        async let codex: Void = self.refreshCodexAccounts()
        async let claude: Void = self.refreshClaudeAccounts()
        async let desktop: Void = self.refreshClaudeDesktopAccounts()
        async let gemini: Void = self.refreshGeminiAccounts()
        _ = await (codex, claude, desktop, gemini)
    }

    /// Refreshes when the panel opens, unless that happened moments ago (focus also returns to the panel after
    /// an alert or a file dialog closes).
    func refreshIfStale() async {
        if let last = self.lastAutomaticRefresh, Date().timeIntervalSince(last) < 10 { return }
        await self.refresh()
    }

    // MARK: - Gemini

    func refreshGeminiAccounts() async {
        guard self.canModifyGeminiAccounts else { return }
        self.isRefreshingGemini = true
        defer { self.isRefreshingGemini = false }
        let store = self.geminiAuthStore
        var profiles: [GeminiCredentialProfile] = []
        var errorMessage: String?
        do {
            profiles = try await Task.detached { try store.savedProfiles() }.value
        } catch {
            errorMessage = "Could not read saved Gemini accounts from Keychain."
        }
        let live: [GeminiAccountSnapshot]
        do {
            live = try await self.fetchGeminiUsage()
        } catch is CancellationError { return
        } catch {
            live = []
            errorMessage = errorMessage ?? (error as? LocalizedError)?.errorDescription
                ?? "Could not check Gemini usage. Open Antigravity or sign in with `agy`, then refresh."
        }
        let savedEmails = Set(profiles.map(\.email))
        var values = live.map { account in
            var value = account
            value.isActive = ["Antigravity", GeminiRemoteUsage.source].contains(value.source) && value.email != nil
            value.isSaved = value.email.map { savedEmails.contains($0.lowercased()) } ?? false
            return value
        }
        for profile in profiles where !values.contains(where: { $0.email?.lowercased() == profile.email }) {
            var value = self.geminiAccounts.first { $0.email?.lowercased() == profile.email }
                ?? GeminiAccountSnapshot(id: profile.email, email: profile.email, plan: nil, source: "Saved account",
                                         windows: [], updatedAt: Date(), usageError: "Open this account to check usage.")
            value.isActive = false
            value.isSaved = true
            values.append(value)
        }
        self.geminiAccounts = values.filter(\.isActive) + values.filter { !$0.isActive }
        self.geminiError = errorMessage
    }

    /// Usage from Antigravity's local server. With the app closed that server is gone, so the app's login is used
    /// to ask Google directly; the `agy` CLI, which is slow and may want a browser sign-in, comes last.
    private func fetchGeminiUsage() async throws -> [GeminiAccountSnapshot] {
        var live: [GeminiAccountSnapshot] = []
        var firstError: Error?
        do { live = try await self.geminiAPI.fetch(source: .antigravity) }
        catch is CancellationError { throw CancellationError() }
        catch { firstError = error }
        guard !live.contains(where: { $0.source == "Antigravity" && $0.email != nil }) else { return live }

        let store = self.geminiAuthStore
        if let login = try? await Task.detached(operation: { try store.current() }).value {
            do {
                let remote = try await self.geminiRemoteUsage.usage(for: login)
                return [remote] + live.filter { $0.email?.lowercased() != remote.email }
            } catch is CancellationError { throw CancellationError() }
            catch { firstError = error }
        }
        guard live.isEmpty else { return live }

        do { return try await self.geminiAPI.fetch(source: .cli) }
        catch is CancellationError { throw CancellationError() }
        catch { throw firstError ?? error }
    }

    var canModifyGeminiAccounts: Bool {
        !self.isRefreshingGemini && self.busyGeminiEmail == nil && !self.isAddingGeminiAccount
    }

    func saveCurrentGemini() async {
        guard self.canModifyGeminiAccounts else { return }
        self.busyGeminiEmail = "current"
        defer { self.busyGeminiEmail = nil }
        let store = self.geminiAuthStore
        do {
            let email = try await self.geminiAPI.currentAccountEmail()
            guard let profile = try await Task.detached(operation: { try store.current() }).value,
                  profile.email == email else { throw GeminiAuthError.identityMismatch }
            try await Task.detached { try store.save(profile) }.value
            self.statusMessage = "Saved Gemini account \(email)"
            self.busyGeminiEmail = nil
            await self.refreshGeminiAccounts()
        } catch { self.errorMessage = error.localizedDescription }
    }

    func switchGeminiTo(email: String) async {
        guard self.canModifyGeminiAccounts else { return }
        self.busyGeminiEmail = email
        defer { self.busyGeminiEmail = nil }
        let api = self.geminiAPI
        let store = self.geminiAuthStore
        let app = GeminiAppController()
        do {
            try await api.requireNoOtherSessions()
            let current = try await Task.detached(operation: { try store.current() }).value
            try await app.launch()
            if let current { try await api.verifyAccount(current.email) }
            try await GeminiAccountSwitcher.switchAccount(to: email, from: current?.email, store: store, stop: {
                try await app.stop()
                try await api.waitForDesktopExit()
            }, launch: { try await app.launch() }, verify: { try await api.verifyAccount($0) })
            self.statusMessage = "Opened Antigravity as \(email)"
        } catch { self.errorMessage = error.localizedDescription }
        self.busyGeminiEmail = nil
        await self.refreshGeminiAccounts()
    }

    func startAddingGeminiAccount() {
        guard self.canModifyGeminiAccounts else { return }
        self.isAddingGeminiAccount = true
        self.geminiLoginTask = Task { await self.addGeminiAccount() }
    }

    private func addGeminiAccount() async {
        defer { self.isAddingGeminiAccount = false; self.geminiLoginTask = nil }
        let store = self.geminiAuthStore
        do {
            try await self.geminiAPI.requireNoOtherSessions()
            try await GeminiAppController().launch()
            if let current = try await Task.detached(operation: { try store.current() }).value {
                try await self.geminiAPI.verifyAccount(current.email)
                try await Task.detached { try store.save(current) }.value
            }
            let email = try await self.geminiAPI.login()
            try Task.checkCancellation()
            guard let profile = try await Task.detached(operation: { try store.current() }).value,
                  profile.email == email else { throw GeminiAuthError.identityMismatch }
            try await Task.detached { try store.save(profile) }.value
            self.statusMessage = "Added Gemini account \(email)"
        } catch is CancellationError {
            self.statusMessage = "Gemini sign-in canceled."
        } catch { self.errorMessage = (error as? GeminiAuthError)?.localizedDescription
            ?? "Gemini sign-in did not complete. Finish sign-in in Antigravity, then save the current account." }
        self.isAddingGeminiAccount = false
        // This task may have been cancelled; refresh in a fresh task so the list still updates.
        await Task { await self.refreshGeminiAccounts() }.value
    }

    func cancelGeminiLogin() async {
        guard self.isAddingGeminiAccount else { return }
        do { try await self.geminiAPI.cancelLogin() }
        catch { self.errorMessage = "Could not cancel Antigravity's browser sign-in. Close its login tab if it remains open." }
        self.geminiLoginTask?.cancel()
    }

    func removeSavedGemini(email: String) async {
        guard self.canModifyGeminiAccounts else { return }
        self.busyGeminiEmail = email
        defer { self.busyGeminiEmail = nil }
        let store = self.geminiAuthStore
        do { try await Task.detached { try store.removeSaved(email: email) }.value }
        catch { self.errorMessage = error.localizedDescription }
        self.busyGeminiEmail = nil
        await self.refreshGeminiAccounts()
    }

    func openAntigravity() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity") else {
            self.errorMessage = "Antigravity is not installed. Install Antigravity and sign in to see Gemini usage."
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Codex

    /// With `fresh`, a refresh already running is followed by another, so a change just made shows up.
    private func refreshCodexAccounts(fresh: Bool = false) async {
        await self.codexRefresh.run(fresh: fresh) { await self.performCodexRefresh() }
    }

    private func performCodexRefresh() async {
        self.isRefreshing = true
        defer {
            self.isRefreshing = false
            self.refreshingEmail = nil
        }
        async let resetStatus: Void = self.refreshCodexResetStatus()

        do {
            let stored = try self.authStore.listAccounts()
            let previousByEmail = Dictionary(uniqueKeysWithValues: self.accounts.map { ($0.email, $0) })
            var values = stored.map { account in
                let previous = previousByEmail[account.email]
                return AccountSnapshot(
                    email: account.email,
                    isActive: account.isActive,
                    usage: previous?.usage,
                    resetCredits: previous?.resetCredits,
                    usageError: nil)
            }
            self.accounts = values
            // One account at a time, the active one first, so it shows as soon as possible.
            for index in Self.activeFirst(stored.indices, isActive: { stored[$0].isActive }) {
                let account = stored[index]
                self.refreshingEmail = account.email
                do {
                    values[index].usage = try await self.api.fetchUsage(auth: account.auth)
                    values[index].usageError = nil
                } catch {
                    values[index].usageError = error.localizedDescription
                }
                values[index].resetCredits = try? await self.api.fetchResetCredits(auth: account.auth)
                self.accounts = values
            }
            self.recommendedEmail = RecommendationEngine.recommendedEmail(accounts: values, now: Date())
            if values.isEmpty {
                self.statusMessage = "No saved accounts yet. Sign in to Codex, then choose Save Current."
            }
        } catch {
            self.errorMessage = error.localizedDescription
        }
        await resetStatus
    }

    private func refreshCodexResetStatus() async {
        do {
            self.codexResetStatus = try await self.codexResetsAPI.fetchStatus()
            self.codexResetStatusError = nil
        } catch {
            self.codexResetStatus = nil
            let apiError = error as? CodexResetsAPIError
            self.codexResetStatusError = CodexResetStatusError(
                message: error.localizedDescription,
                responseCode: apiError?.responseCode)
        }
    }

    func dismissCodexResetStatusError() {
        self.codexResetStatusError = nil
    }

    var canRemoveCodexAccount: Bool {
        !self.isRefreshing && !self.isRefreshingExpired && self.busyEmail == nil
    }

    func removeCodexAccount(email: String) {
        guard self.canRemoveCodexAccount, self.accounts.contains(where: { $0.email == email }) else { return }
        do {
            try self.authStore.removeSavedAccount(email: email)
            self.accounts.removeAll { $0.email == email }
            self.recommendedEmail = RecommendationEngine.recommendedEmail(accounts: self.accounts, now: Date())
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func saveCurrent() async {
        await self.perform {
            let email = try self.authStore.saveCurrent()
            self.statusMessage = "Saved \(email)"
            await self.refreshCodexAccounts(fresh: true)
        }
    }

    func switchTo(email: String) async {
        guard self.canRemoveCodexAccount else { return }
        self.busyEmail = email
        defer { self.busyEmail = nil }
        do {
            let changed = try self.authStore.load(email: email)
            if !changed {
                self.statusMessage = "\(email) is already active"
                return
            }
            self.statusMessage = "Loaded \(email)"
            if UserDefaults.standard.object(forKey: "restartAfterSwitch") as? Bool ?? true {
                try await CodexRestarter.restart(beforeLaunch: CodexRestarter.syncLocalProjects)
                self.statusMessage = "Loaded \(email) and restarted ChatGPT"
            }
            self.busyEmail = nil
            await self.refreshCodexAccounts(fresh: true)
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func changeCodexProjects(email: String, backup: URL? = nil) async {
        guard self.canRemoveCodexAccount else { return }
        self.busyEmail = email
        defer { self.busyEmail = nil }
        let arguments = backup.map { ["_restore-projects-after-quit", email, $0.path] }
            ?? ["_delete-projects-after-quit", email]
        await self.perform {
            try await CodexRestarter.restart(beforeLaunch: {
                try await CodexRestarter.projectCommand(arguments)
            })
            self.statusMessage = backup == nil ? "Deleted local projects for \(email)" : "Restored local projects for \(email)"
        }
    }

    var projectBackupsDirectory: URL {
        self.authStore.savedDirectory.appendingPathComponent("project-backups", isDirectory: true)
    }

    func logout() async {
        guard self.canRemoveCodexAccount else { return }
        self.busyEmail = self.activeEmail ?? "ChatGPT"
        defer { self.busyEmail = nil }
        await self.perform {
            let email = try self.authStore.logout()
            try await CodexRestarter.restart()
            self.statusMessage = "Logged out \(email)"
            self.busyEmail = nil
            await self.refreshCodexAccounts(fresh: true)
        }
    }

    func restartCodex() async {
        guard self.canRemoveCodexAccount else { return }
        self.busyEmail = self.activeEmail ?? "ChatGPT"
        defer { self.busyEmail = nil }
        await self.perform {
            try await CodexRestarter.restart(beforeLaunch: CodexRestarter.syncLocalProjects)
            self.statusMessage = "ChatGPT restarted"
        }
    }

    func refreshExpired() async {
        guard !self.isRefreshingExpired, !self.isRefreshing, self.busyEmail == nil else { return }
        self.isRefreshingExpired = true
        defer { self.isRefreshingExpired = false }

        do {
            try self.authStore.syncActiveAccountIfSaved()
            let accounts = try self.authStore.listAccounts()
            let expired = accounts.filter { $0.auth.needsRefresh() }
            guard !expired.isEmpty else {
                self.statusMessage = "All saved accounts already have fresh credentials."
                return
            }

            var refreshedEmails: [String] = []
            var failures: [String] = []
            for account in expired {
                do {
                    let refreshed = try await self.api.refreshAuth(account.auth)
                    try self.authStore.saveRefreshed(
                        refreshed,
                        for: account.email,
                        isActive: account.isActive)
                    refreshedEmails.append(account.email)
                } catch {
                    failures.append("\(account.email): \(error.localizedDescription)")
                }
            }

            await self.refreshCodexAccounts(fresh: true)
            var lines = ["Refreshed \(refreshedEmails.count) of \(expired.count) expired account(s)."]
            if !failures.isEmpty {
                lines.append("")
                lines.append(contentsOf: failures)
            }
            self.statusMessage = lines.joined(separator: "\n")
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func openSavedAccountsFolder() {
        NSWorkspace.shared.open(self.authStore.savedDirectory)
    }

    // MARK: - Claude Code

    /// With `fresh`, a refresh already running is followed by another, so a change just made shows up.
    func refreshClaudeAccounts(fresh: Bool = false) async {
        await self.claudeRefresh.run(fresh: fresh) { await self.performClaudeRefresh() }
    }

    private func performClaudeRefresh() async {
        self.isRefreshingClaude = true
        defer {
            self.isRefreshingClaude = false
            self.refreshingClaudeEmail = nil
        }
        let store = self.claudeAuthStore
        var stored: [StoredClaudeAccount] = []
        do {
            stored = try await Task.detached { try store.listAccounts() }.value
        } catch {
            self.errorMessage = error.localizedDescription
        }
        let (live, liveErrors) = await self.readLiveClaudeLogins()

        struct Entry {
            let email: String
            var isActive: Bool
            var credentials: ClaudeOAuthCredentials
            var detail: String
            var isSaved: Bool
            var isLive: Bool
            var error: String?
        }
        var entries: [Entry] = []
        var liveData: [String: Data] = [:]

        for (index, login) in live.enumerated() {
            let email = await self.claudeEmail(for: login.credentials, saved: stored)
                ?? "Claude Code login \(index + 1)"
            guard !entries.contains(where: { $0.email == email }) else { continue }
            liveData[email] = login.data
            // Keep the saved copy on the newest token of this login, so it still works after a switch made
            // outside this app (such as `claude /login`).
            if let savedIndex = stored.firstIndex(where: { $0.email == email }) {
                let saved = stored[savedIndex]
                let liveExpiry = login.credentials.expiresAt ?? .distantPast
                if saved.data != login.data, liveExpiry >= (saved.credentials.expiresAt ?? .distantPast),
                   (try? store.save(login.data, email: email)) != nil
                {
                    stored[savedIndex] = StoredClaudeAccount(email: email, credentials: login.credentials, data: login.data)
                }
            }
            entries.append(Entry(
                email: email,
                isActive: login.isDefault,
                credentials: login.credentials,
                detail: login.label,
                isSaved: false,
                isLive: true,
                error: liveErrors[index]))
        }

        for account in stored {
            if let index = entries.firstIndex(where: { $0.email == account.email }) {
                entries[index].isSaved = true
                entries[index].detail += " · saved"
                continue
            }
            // Not signed in anywhere, so this app holds the only copy and renews it before it runs out.
            var credentials = account.credentials
            var renewalError: String?
            if credentials.accessTokenExpires(within: Self.claudeRenewalMargin) {
                do {
                    credentials = try ClaudeAuthStore.decode(await self.renewSavedClaudeLogin(account))
                } catch ClaudeTokenRefreshError.invalidGrant {
                    renewalError = ClaudeTokenRefreshError.invalidGrant.localizedDescription
                } catch {
                    // Usage can still be read while the old token lasts.
                    if credentials.accessTokenExpires(within: 0) { renewalError = error.localizedDescription }
                }
            }
            entries.append(Entry(
                email: account.email,
                isActive: false,
                credentials: credentials,
                detail: "Saved",
                isSaved: true,
                isLive: false,
                error: renewalError))
        }

        let now = Date()
        for index in entries.indices {
            if let note = Self.claudeSignInExpiryNote(entries[index].credentials, now: now) {
                entries[index].detail += " · \(note)"
            }
        }

        self.claudeLiveDataByEmail = liveData
        let previousByEmail = Dictionary(
            self.claudeAccounts.map { ($0.email, $0) },
            uniquingKeysWith: { first, _ in first })
        var values = entries.map { entry in
            ClaudeAccountSnapshot(
                email: entry.email,
                isActive: entry.isActive,
                usage: previousByEmail[entry.email]?.usage,
                usageError: entry.error,
                detail: entry.detail,
                isSaved: entry.isSaved)
        }
        self.claudeAccounts = values
        for index in Self.activeFirst(entries.indices, isActive: { entries[$0].isActive }) where entries[index].error == nil {
            self.refreshingClaudeEmail = entries[index].email
            do {
                values[index].usage = try await self.claudeAPI.fetchUsage(credentials: entries[index].credentials)
                values[index].usageError = nil
            } catch ClaudeAPIError.unauthorized where entries[index].isLive {
                values[index].usageError = "Sign-in token was rejected. Run `claude` once to renew it."
            } catch {
                values[index].usageError = error.localizedDescription
            }
            self.claudeAccounts = values
        }
        self.claudeRecommendedEmail = ClaudeRecommendationEngine.recommendedEmail(accounts: values, now: Date())
    }

    /// Reads the signed-in logins and renews any whose token ran out, but only while no `claude` runs: a running
    /// `claude` renews its own login, and this app must not spend the same refresh token. Returns the logins and,
    /// by index, why one could not be renewed.
    private func readLiveClaudeLogins() async -> ([LiveClaudeLogin], [Int: String]) {
        let store = self.claudeAuthStore
        return await self.claudeLoginLock.withLock {
            var live = await Task.detached { store.liveLogins() }.value
            var errors: [Int: String] = [:]
            let expired = live.indices.filter { live[$0].credentials.accessTokenExpires(within: 60) }
            guard !expired.isEmpty else { return (live, errors) }
            let running = await Task.detached { ClaudeCodeProcesses.runningPIDs() }.value
            for index in expired {
                switch running?.isEmpty {
                case true?:
                    do {
                        live[index] = try await self.renewLiveClaudeLogin(live[index])
                    } catch {
                        errors[index] = error.localizedDescription
                    }
                case false?:
                    errors[index] = "Sign-in token expired. A running `claude` renews it the next time it is used."
                case nil:
                    errors[index] = "Sign-in token expired. Run `claude` once to renew it."
                }
            }
            return (live, errors)
        }
    }

    /// Saved logins are renewed when their access token has less than this left.
    private static let claudeRenewalMargin: TimeInterval = 60 * 60

    /// The account email for a login: from the saved copy with the same account ID, an earlier lookup, or Claude.
    private func claudeEmail(for credentials: ClaudeOAuthCredentials, saved: [StoredClaudeAccount]) async -> String? {
        if let uuid = credentials.accountUUID {
            if let match = saved.first(where: { $0.credentials.accountUUID == uuid }) { return match.email }
            if let known = self.claudeEmailByAccountUUID[uuid] { return known }
        }
        guard let fetched = try? await self.claudeAPI.fetchEmail(credentials: credentials), !fetched.isEmpty else {
            return nil
        }
        if let uuid = credentials.accountUUID { self.claudeEmailByAccountUUID[uuid] = fetched }
        return fetched
    }

    private static func claudeSignInExpiryNote(_ credentials: ClaudeOAuthCredentials, now: Date) -> String? {
        guard let expiry = credentials.refreshTokenExpiresAt else { return nil }
        let days = expiry.timeIntervalSince(now) / 86400
        if days <= 0 { return "sign-in expired" }
        guard days < 5 else { return nil }
        return days < 1 ? "sign-in ends within a day" : "sign-in ends in \(Int(days)) days"
    }

    var canRemoveClaudeAccount: Bool {
        !self.isRefreshingClaude && self.busyClaudeEmail == nil
    }

    func removeClaudeAccount(email: String) {
        guard self.canRemoveClaudeAccount,
              let index = self.claudeAccounts.firstIndex(where: { $0.email == email }),
              self.claudeAccounts[index].isSaved
        else { return }
        do {
            try self.claudeAuthStore.removeSavedAccount(email: email)
            if self.claudeLiveDataByEmail[email] != nil {
                // Still signed in; only the saved copy is gone.
                self.claudeAccounts[index].isSaved = false
                self.claudeAccounts[index].detail = self.claudeAccounts[index].detail?
                    .replacingOccurrences(of: " · saved", with: "")
                return
            }
            self.claudeAccounts.removeAll { $0.email == email }
            self.claudeRecommendedEmail = ClaudeRecommendationEngine.recommendedEmail(
                accounts: self.claudeAccounts, now: Date())
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func saveCurrentClaude() async {
        let store = self.claudeAuthStore
        do {
            guard let current = try await Task.detached(operation: { try store.currentLogin() }).value else {
                self.errorMessage = "Sign in to Claude Code first (no Claude Code login was found)."
                return
            }
            let saved = try await Task.detached { try store.listAccounts() }.value
            guard let email = await self.claudeEmail(for: current.credentials, saved: saved) else {
                self.errorMessage = "Claude did not return an account email."
                return
            }
            try store.save(current.data, email: email)
            self.statusMessage = "Saved Claude account \(email)"
            await self.refreshClaudeAccounts(fresh: true)
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func switchClaudeTo(email: String) async {
        guard self.busyClaudeEmail == nil else { return }
        self.busyClaudeEmail = email
        defer { self.busyClaudeEmail = nil }
        do {
            guard let message = try await self.claudeLoginLock.withLock({ try await self.replaceClaudeLogin(with: email) })
            else { return }
            self.statusMessage = message
            self.busyClaudeEmail = nil
            await self.refreshClaudeAccounts(fresh: true)
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    /// Makes `email` the signed-in Claude Code login. Runs under `claudeLoginLock`, so nothing renews or replaces
    /// the signed-in login meanwhile. Returns the status to show, or `nil` when nothing changed.
    private func replaceClaudeLogin(with email: String) async throws -> String? {
        let store = self.claudeAuthStore
        let saved = try await Task.detached { try store.listAccounts() }.value
        let current = try await Task.detached { try store.currentLogin() }.value
        var outgoingEmail: String?
        if let current {
            guard let activeEmail = await self.claudeEmail(for: current.credentials, saved: saved) else {
                throw ClaudeSwitchError.unknownCurrentAccount
            }
            if activeEmail == email {
                self.statusMessage = "\(email) is already active"
                return nil
            }
            outgoingEmail = activeEmail
        }

        // A login signed in through another CLAUDE_CONFIG_DIR is renewed by the `claude` using it; a second copy
        // in the default place would spend the same refresh token and sign one of them out.
        if self.claudeLiveDataByEmail[email] != nil {
            throw ClaudeSwitchError.signedInElsewhere(email)
        }
        guard let account = saved.first(where: { $0.email == email }) else {
            throw ClaudeAuthStoreError.accountNotFound(email)
        }
        // Renew a saved copy that is about to expire before handing it over, so `claude` starts with a working
        // token, and so a sign-in that can no longer be renewed is caught before the current login is replaced.
        // This also waits for a renewal of the same token already running.
        var data = account.data
        if account.credentials.accessTokenExpires(within: Self.claudeRenewalMargin) {
            do {
                data = try await self.renewSavedClaudeLogin(account)
            } catch ClaudeTokenRefreshError.invalidGrant {
                throw ClaudeTokenRefreshError.invalidGrant
            } catch ClaudeTokenRefreshError.noRefreshToken {
                throw ClaudeTokenRefreshError.noRefreshToken
            } catch {
                // A passing failure: `claude` renews the token itself when it starts.
            }
        }

        if let current, let outgoingEmail {
            // Keep the outgoing login (with its latest refresh token) before replacing it.
            try store.save(current.data, email: outgoingEmail)
        }
        let activated = data
        try await Task.detached { try store.activate(activated, replacing: current) }.value
        if let outgoingEmail { await self.holdClaudeLogin(email: outgoingEmail) }
        let running = await Task.detached { ClaudeCodeProcesses.runningPIDs()?.count }.value ?? 0
        return running > 0
            ? "Loaded Claude Code account \(email). \(running) running claude session(s) still use the previous "
                + "account; restart them."
            : "Loaded Claude Code account \(email)."
    }

    func nextClaude() async {
        guard let email = Self.emailAfterActive(in: self.claudeAccounts) else {
            self.errorMessage = ClaudeAuthStoreError.noSavedAccounts.localizedDescription
            return
        }
        await self.switchClaudeTo(email: email)
    }

    func maxingClaude() async {
        guard let email = self.claudeRecommendedEmail else {
            self.errorMessage = "No Claude account has usable session quota data."
            return
        }
        await self.switchClaudeTo(email: email)
    }

    // MARK: Claude Code token renewal

    /// Renews a saved login that no `claude` uses and writes the result back to the saved copy.
    private func renewSavedClaudeLogin(_ account: StoredClaudeAccount) async throws -> Data {
        if await self.claudeLoginIsHeld(email: account.email) { throw ClaudeTokenRefreshError.heldByRunningClaude }
        do {
            let data = try await self.renewClaudeLogin(account.data)
            try self.claudeAuthStore.save(data, email: account.email)
            return data
        } catch ClaudeTokenRefreshError.invalidGrant {
            // Something else may have renewed the saved copy meanwhile; its newer token is still good.
            if let current = self.claudeAuthStore.savedData(email: account.email),
               let credentials = try? ClaudeAuthStore.decode(current),
               credentials.refreshToken != account.credentials.refreshToken,
               !credentials.accessTokenExpires(within: 0)
            {
                return current
            }
            throw ClaudeTokenRefreshError.invalidGrant
        }
    }

    /// Renews a signed-in login and writes it back where Claude Code keeps it. Only safe while no `claude` runs,
    /// and only under `claudeLoginLock`.
    private func renewLiveClaudeLogin(_ login: LiveClaudeLogin) async throws -> LiveClaudeLogin {
        let data = try await self.renewClaudeLogin(login.data)
        let store = self.claudeAuthStore
        try await Task.detached { try store.writeLive(data, to: login.source) }.value
        return LiveClaudeLogin(
            source: login.source,
            credentials: try ClaudeAuthStore.decode(data),
            data: data,
            isDefault: login.isDefault)
    }

    /// Spends the refresh token in `data` at most once and returns the renewed JSON. Calls for the same token get
    /// the same result, a rejected token is never retried, and other failures wait a few minutes before a retry.
    private func renewClaudeLogin(_ data: Data) async throws -> Data {
        let credentials = try ClaudeAuthStore.decode(data)
        guard let key = ClaudeCredentialsJSON.fingerprint(credentials.refreshToken) else {
            throw ClaudeTokenRefreshError.noRefreshToken
        }
        if self.claudeDeadRefreshTokens.contains(key) { throw ClaudeTokenRefreshError.invalidGrant }
        if let renewal = self.claudeRenewals[key] { return try await renewal.value }
        if let failure = self.claudeRenewalFailures[key], Date().timeIntervalSince(failure.at) < 5 * 60 {
            throw failure.error
        }

        let refresher = self.claudeTokenRefresher
        let renewal = Task { () throws -> Data in
            let token = try await refresher.refresh(refreshToken: credentials.refreshToken)
            return try ClaudeCredentialsJSON.applying(token, to: data)
        }
        self.claudeRenewals[key] = renewal
        do {
            let renewed = try await renewal.value
            self.claudeRenewalFailures[key] = nil
            return renewed
        } catch {
            self.claudeRenewals[key] = nil
            if case ClaudeTokenRefreshError.invalidGrant = error {
                self.claudeDeadRefreshTokens.insert(key)
            } else {
                self.claudeRenewalFailures[key] = (Date(), error)
            }
            throw error
        }
    }

    private static let heldClaudeLoginsKey = "claudeLoginsHeldByOlderSessions"

    /// After a switch away from a login, `claude` sessions that were already running may still hold it in memory
    /// and renew it, which would spend the same refresh token as this app. Their process IDs are kept per email
    /// until they exit.
    private func holdClaudeLogin(email: String) async {
        guard let running = await Task.detached(operation: { ClaudeCodeProcesses.runningPIDs() }).value,
              !running.isEmpty
        else { return }
        var held = UserDefaults.standard.dictionary(forKey: Self.heldClaudeLoginsKey) as? [String: [Int]] ?? [:]
        held[email] = running.map(Int.init)
        UserDefaults.standard.set(held, forKey: Self.heldClaudeLoginsKey)
    }

    private func claudeLoginIsHeld(email: String) async -> Bool {
        var held = UserDefaults.standard.dictionary(forKey: Self.heldClaudeLoginsKey) as? [String: [Int]] ?? [:]
        guard let pids = held[email] else { return false }
        // Unknown means unsafe.
        guard let running = await Task.detached(operation: { ClaudeCodeProcesses.runningPIDs() }).value else {
            return true
        }
        let stillRunning = pids.filter { running.contains(Int32($0)) }
        held[email] = stillRunning.isEmpty ? nil : stillRunning
        UserDefaults.standard.set(held, forKey: Self.heldClaudeLoginsKey)
        return !stillRunning.isEmpty
    }

    // MARK: - Claude desktop

    /// Every Claude desktop profile (the normal Claude folder plus the ones created here) is read for its
    /// signed-in account and quota. This is independent of Claude Code.
    func refreshClaudeDesktopAccounts(fresh: Bool = false) async {
        await self.claudeDesktopRefresh.run(fresh: fresh) { await self.performClaudeDesktopRefresh() }
    }

    private func performClaudeDesktopRefresh() async {
        self.isRefreshingClaudeDesktop = true
        defer {
            self.isRefreshingClaudeDesktop = false
            self.refreshingClaudeDesktopEmail = nil
        }
        self.claudeDesktopError = nil
        let profiles = self.claudeDesktopProfiles.listProfiles().filter {
            !self.hiddenClaudeProfiles.contains($0.name)
        }
        guard !profiles.isEmpty else {
            self.claudeDesktopAccounts = []
            self.claudeDesktopRecommendedEmail = nil
            self.claudeDesktopProfileByEmail = [:]
            return
        }

        let launcher = self.claudeDesktopLauncher
        let instances = await Task.detached { launcher.runningInstances() }.value
        let previousByEmail = Dictionary(
            self.claudeDesktopAccounts.map { ($0.email, $0) },
            uniquingKeysWith: { first, _ in first })
        var values: [ClaudeAccountSnapshot] = []
        var profileByEmail: [String: ClaudeDesktopProfile] = [:]
        var desktopErrors: [String] = []

        for profile in profiles {
            let reader = ClaudeDesktopSessionReader(dataDirectory: profile.dataDirectory)
            let sessionKeys: [String]
            do {
                sessionKeys = try await Task.detached { try reader.readSessionKeys() }.value
            } catch ClaudeDesktopSessionError.cookieStoreMissing, ClaudeDesktopSessionError.noSessionKey {
                continue // Not signed in yet (for example, a profile whose sign-in is still in progress).
            } catch {
                desktopErrors.append("\(profile.name): \(error.localizedDescription)")
                continue
            }

            let knownEmail = self.claudeDesktopProfileByEmail.first { $0.value.name == profile.name }?.key
            self.refreshingClaudeDesktopEmail = knownEmail
            // Newest sign-in first; an older account's cookie can linger in the same profile.
            var sessionKey = sessionKeys[0]
            var fetchedEmail: String?
            for candidate in sessionKeys {
                if let email = try? await self.claudeWebAPI.fetchEmail(sessionKey: candidate) {
                    sessionKey = candidate
                    fetchedEmail = email
                    break
                }
            }
            let email = fetchedEmail ?? knownEmail ?? "Claude (\(profile.name))"
            guard profileByEmail[email] == nil else { continue } // Two profiles signed in to one account.

            var snapshot = ClaudeAccountSnapshot(
                email: email,
                isActive: ClaudeDesktopLauncher.instance(for: profile, in: instances) != nil,
                usage: previousByEmail[email]?.usage,
                usageError: nil,
                detail: "Profile: \(profile.name)")
            profileByEmail[email] = profile
            self.refreshingClaudeDesktopEmail = email

            do {
                snapshot.usage = try await self.claudeWebAPI.fetchUsage(sessionKey: sessionKey)
            } catch {
                snapshot.usageError = error.localizedDescription
            }
            values.append(snapshot)
        }

        // Keep existing cards visible until every desktop profile has been checked.
        self.claudeDesktopProfileByEmail = profileByEmail
        self.claudeDesktopAccounts = values
        self.claudeDesktopRecommendedEmail = ClaudeRecommendationEngine.recommendedEmail(accounts: values, now: Date())
        self.claudeDesktopError = desktopErrors.isEmpty ? nil : desktopErrors.joined(separator: "\n")
    }

    /// Creates a new empty Claude profile and opens it so the next account can be signed in.
    func addClaudeProfile() async {
        guard self.busyClaudeDesktopEmail == nil else { return }
        do {
            let profile = try self.claudeDesktopProfiles.createProfile(named: self.claudeDesktopProfiles.nextProfileName())
            try await self.claudeDesktopLauncher.open(profile)
            self.statusMessage = "Opened a new Claude window. Sign in with the emailed code, then reopen this menu."
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func switchClaudeDesktopTo(email: String) async {
        guard self.busyClaudeDesktopEmail == nil else { return }
        guard let profile = self.claudeDesktopProfileByEmail[email] else {
            self.errorMessage = "No Claude profile was found for \(email)."
            return
        }
        self.busyClaudeDesktopEmail = email
        defer { self.busyClaudeDesktopEmail = nil }
        do {
            try await self.claudeDesktopLauncher.open(profile)
            self.statusMessage = "Opened Claude as \(email)"
            try? await Task.sleep(for: .seconds(2))
            await self.refreshClaudeDesktopAccounts(fresh: true)
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func nextClaudeDesktop() async {
        guard let email = Self.emailAfterActive(in: self.claudeDesktopAccounts) else {
            self.errorMessage = "No Claude desktop accounts were found."
            return
        }
        await self.switchClaudeDesktopTo(email: email)
    }

    func maxingClaudeDesktop() async {
        guard let email = self.claudeDesktopRecommendedEmail else {
            self.errorMessage = "No Claude desktop account has usable session quota data."
            return
        }
        await self.switchClaudeDesktopTo(email: email)
    }

    var canRemoveClaudeDesktopAccount: Bool {
        !self.isRefreshingClaudeDesktop && self.busyClaudeDesktopEmail == nil
    }

    /// Hides the desktop profile from the list. The profile folder and its sign-in stay on disk.
    func removeClaudeDesktopAccount(email: String) {
        guard self.canRemoveClaudeDesktopAccount,
              self.claudeDesktopAccounts.contains(where: { $0.email == email }),
              let profile = self.claudeDesktopProfileByEmail[email]
        else { return }
        if !self.hiddenClaudeProfiles.contains(profile.name) {
            self.hiddenClaudeProfiles.append(profile.name)
            UserDefaults.standard.set(self.hiddenClaudeProfiles, forKey: Self.hiddenClaudeProfilesKey)
        }
        self.claudeDesktopProfileByEmail.removeValue(forKey: email)
        self.claudeDesktopAccounts.removeAll { $0.email == email }
        self.claudeDesktopRecommendedEmail = ClaudeRecommendationEngine.recommendedEmail(
            accounts: self.claudeDesktopAccounts, now: Date())
    }

    func restoreHiddenClaudeProfiles() async {
        guard self.canRemoveClaudeDesktopAccount else { return }
        self.hiddenClaudeProfiles = []
        UserDefaults.standard.removeObject(forKey: Self.hiddenClaudeProfilesKey)
        await self.refreshClaudeDesktopAccounts(fresh: true)
    }

    // MARK: - Helpers

    /// The account after the active one, wrapping around; the first one when none is active.
    private static func emailAfterActive(in accounts: [ClaudeAccountSnapshot]) -> String? {
        guard !accounts.isEmpty else { return nil }
        let next = accounts.firstIndex(where: \.isActive).map { ($0 + 1) % accounts.count } ?? 0
        return accounts[next].email
    }

    /// `indices` with the active ones first, otherwise in order.
    private static func activeFirst(_ indices: Range<Int>, isActive: (Int) -> Bool) -> [Int] {
        indices.filter(isActive) + indices.filter { !isActive($0) }
    }

    private func perform(_ action: () async throws -> Void) async {
        do {
            try await action()
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }
}

enum ClaudeSwitchError: LocalizedError {
    case unknownCurrentAccount
    case signedInElsewhere(String)

    var errorDescription: String? {
        switch self {
        case .unknownCurrentAccount:
            "Could not identify the current Claude Code account, so it was not replaced."
        case let .signedInElsewhere(email):
            "\(email) is signed in through a custom CLAUDE_CONFIG_DIR. Use that configuration, or sign it out "
                + "there and save it here first; two copies of one login sign each other out."
        }
    }
}
