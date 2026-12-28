import Darwin
import Foundation
import Security

struct GeminiLocalServer: Sendable {
    enum Kind: Int, Sendable { case app, cli, ide }
    let pid: Int32
    let kind: Kind
    let csrfToken: String?
    let extensionPort: Int?
    let extensionToken: String?
}

struct GeminiAPI: Sendable {
    typealias Command = @Sendable (String, [String], TimeInterval) async throws -> Data
    typealias Endpoint = (scheme: String, port: Int, token: String?)
    typealias Loader = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let command: Command
    let load: Loader
    let loginLoad: Loader
    let environment: [String: String]
    private static let delegate = GeminiLocalSessionDelegate()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()
    private static let loginSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 125
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    init(
        command: @escaping Command = { try await GeminiCommand.run($0, $1, timeout: $2) },
        load: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await GeminiAPI.session.data(for: $0)
        }, environment: [String: String] = ProcessInfo.processInfo.environment,
        loginLoad: @escaping Loader = { try await GeminiAPI.loginSession.data(for: $0) })
    {
        self.command = command
        self.load = load
        self.environment = environment
        self.loginLoad = loginLoad
    }

    func fetch(source: GeminiUsageSource) async throws -> [GeminiAccountSnapshot] {
        let data = try await self.command("/bin/ps", ["-axo", "uid=,pid=,command="], 3)
        let servers = Self.servers(from: String(decoding: data, as: UTF8.self), uid: getuid())
        let kinds: [GeminiLocalServer.Kind] = switch source {
        case .auto: [.app, .cli, .ide]
        case .antigravity: [.app, .ide]
        case .cli: [.cli]
        }
        var lastError: Error = GeminiUsageError.notRunning
        for kind in kinds {
            var accounts: [GeminiAccountSnapshot] = []
            for server in servers where server.kind == kind {
                do {
                    let account = try await self.fetch(server: server)
                    if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                        if account.windows.count > accounts[index].windows.count { accounts[index] = account }
                    } else { accounts.append(account) }
                } catch is CancellationError { throw CancellationError() }
                catch { lastError = error }
            }
            if !accounts.isEmpty { return accounts }
            if kind == .cli, let cli = self.cliPath() {
                do { return [try await self.fetchCLI(path: cli)] }
                catch is CancellationError { throw CancellationError() }
                catch { lastError = error }
            }
        }
        throw lastError
    }

    private func fetch(server: GeminiLocalServer) async throws -> GeminiAccountSnapshot {
        let endpoints = try await self.endpoints(server: server)
        let source = switch server.kind {
        case .app: "Antigravity"
        case .cli: "agy CLI"
        case .ide: "Antigravity IDE"
        }
        var lastError: Error = GeminiUsageError.noQuota
        let deadline = Date().addingTimeInterval(12)
        for endpoint in endpoints {
            guard Date() < deadline else { break }
            let summary = try? await self.request("RetrieveUserQuotaSummary", endpoint: endpoint)
            try Task.checkCancellation()
            let status = try? await self.request("GetUserStatus", endpoint: endpoint)
            try Task.checkCancellation()
            if let summary, let snapshot = try? GeminiUsageParser.parse(summary, source: source, identity: status) {
                return Self.identify(snapshot, pid: server.pid)
            }
            if let status, let snapshot = try? GeminiUsageParser.parse(status, source: source) {
                return Self.identify(snapshot, pid: server.pid)
            }
            do {
                let configs = try await self.request("GetCommandModelConfigs", endpoint: endpoint)
                return Self.identify(try GeminiUsageParser.parse(configs, source: source, identity: status), pid: server.pid)
            } catch is CancellationError { throw CancellationError() }
            catch { lastError = error }
        }
        throw lastError
    }

    private func endpoints(server: GeminiLocalServer) async throws -> [Endpoint] {
        var token = server.csrfToken
        if token == nil {
            // New desktop releases pass the CSRF token in the child's environment instead of argv.
            let data = try await self.command("/bin/ps", ["eww", "-p", "\(server.pid)", "-o", "command="], 3)
            token = Self.environmentToken(String(decoding: data, as: UTF8.self))
        }
        guard token != nil || server.kind == .cli else { throw GeminiUsageError.authentication }
        let listeners = try await self.command(
            "/usr/sbin/lsof", ["-nP", "-a", "-p", "\(server.pid)", "-iTCP", "-sTCP:LISTEN", "-Fn"], 3)
        let ports = Self.ports(from: String(decoding: listeners, as: UTF8.self))
        var endpoints = ports.map { (scheme: "https", port: $0, token: token) }
        if let port = server.extensionPort {
            endpoints.append((scheme: "http", port: port, token: server.extensionToken ?? token))
        }
        return endpoints
    }

    private static func identify(_ snapshot: GeminiAccountSnapshot, pid: Int32) -> GeminiAccountSnapshot {
        GeminiAccountSnapshot(
            id: snapshot.email?.lowercased() ?? "\(snapshot.source)-\(pid)", email: snapshot.email,
            plan: snapshot.plan, source: snapshot.source, windows: snapshot.windows, updatedAt: snapshot.updatedAt)
    }

    private func request(_ method: String, endpoint: Endpoint, body: [String: Any]? = nil,
                         timeout: TimeInterval = 2) async throws -> Data {
        let url = URL(string: "\(endpoint.scheme)://127.0.0.1:\(endpoint.port)/exa.language_server_pb.LanguageServerService/\(method)")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        if let token = endpoint.token { request.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body ?? (method == "RetrieveUserQuotaSummary"
            ? ["forceRefresh": true] : ["metadata": ["ideName": "antigravity", "extensionName": "antigravity",
                                                   "ideVersion": "unknown", "locale": "en"]]))
        let (data, response) = try await (timeout > 4 ? self.loginLoad : self.load)(request)
        guard let http = response as? HTTPURLResponse else { throw GeminiUsageError.noQuota }
        if http.statusCode == 401 || http.statusCode == 403 { throw GeminiUsageError.authentication }
        guard http.statusCode == 200 else { throw GeminiUsageError.server(http.statusCode) }
        guard data.count <= 1_048_576 else { throw GeminiUsageError.outputLimit }
        return data
    }

    private func desktopServers() async throws -> [GeminiLocalServer] {
        let data = try await self.command("/bin/ps", ["-axo", "uid=,pid=,command="], 3)
        return Self.servers(from: String(decoding: data, as: UTF8.self), uid: getuid()).filter { $0.kind == .app }
    }

    private func applicationEndpoint() async throws -> Endpoint {
        for server in try await self.desktopServers() {
            for endpoint in try await self.endpoints(server: server) {
                do {
                    let data = try await self.request("GetAuthStatus", endpoint: endpoint, body: [:])
                    let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    if root?["authResult"] is [String: Any] { return endpoint }
                } catch is CancellationError { throw CancellationError() }
                catch { continue }
            }
        }
        throw GeminiUsageError.notRunning
    }

    func currentAccountEmail() async throws -> String {
        let endpoint = try await self.applicationEndpoint()
        let data = try await self.request("GetUserStatus", endpoint: endpoint)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let status = root?["userStatus"] as? [String: Any], let email = status["email"] as? String,
              !email.isEmpty else { throw GeminiAuthError.identityMismatch }
        return email.lowercased()
    }

    func verifyAccount(_ email: String, timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            try Task.checkCancellation()
            if let current = try? await self.currentAccountEmail() {
                guard current == email.lowercased() else { throw GeminiAuthError.identityMismatch }
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        } while Date() < deadline
        throw GeminiAuthError.appDidNotStart
    }

    func waitForDesktopExit() async throws {
        let deadline = Date().addingTimeInterval(5)
        while try await !self.desktopServers().isEmpty {
            guard Date() < deadline else { throw GeminiAuthError.appDidNotQuit }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func requireNoOtherSessions() async throws {
        let data = try await self.command("/bin/ps", ["-axo", "uid=,pid=,command="], 3)
        guard !Self.servers(from: String(decoding: data, as: UTF8.self), uid: getuid())
            .contains(where: { $0.kind != .app }) else { throw GeminiAuthError.otherSessions }
    }

    func login() async throws -> String {
        let deadline = Date().addingTimeInterval(15)
        var endpoint: Endpoint?
        repeat {
            try Task.checkCancellation()
            endpoint = try? await self.applicationEndpoint()
            if endpoint == nil { try await Task.sleep(for: .milliseconds(250)) }
        } while endpoint == nil && Date() < deadline
        guard let endpoint else { throw GeminiUsageError.notRunning }
        // Login is invoked only by Add Account. Antigravity owns the browser flow and native token storage.
        let data = try await self.request("Login", endpoint: endpoint, body: ["isGcpTos": false], timeout: 120)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let result = root?["authResult"] as? [String: Any], result["hasValidAuth"] as? Bool == true else {
            throw GeminiAuthError.loginFailed
        }
        return try await self.currentAccountEmail()
    }

    func cancelLogin() async throws {
        let endpoint = try await self.applicationEndpoint()
        _ = try await self.request("CancelLogin", endpoint: endpoint, body: [:])
    }

    func cliPath() -> String? {
        let files = FileManager.default
        if let override = self.environment["ANTIGRAVITY_CLI_PATH"] {
            return files.isExecutableFile(atPath: override) ? override : nil
        }
        let home = files.homeDirectoryForCurrentUser.path
        let paths = (self.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/agy" } +
            ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
             "/Applications/Gemini.app/Contents/Helpers/agy", "\(home)/Applications/Gemini.app/Contents/Helpers/agy",
             "/Applications/Gemini.app/Contents/Resources/bin/agy", "\(home)/Applications/Gemini.app/Contents/Resources/bin/agy"]
        return paths.first(where: files.isExecutableFile(atPath:))
    }

    private func fetchCLI(path: String) async throws -> GeminiAccountSnapshot {
        var environment = self.environment
        for key in [
            "ANTIGRAVITY_OAUTH_CREDENTIALS_JSON",
            "ANTIGRAVITY_OAUTH_CLIENT_ID",
            "ANTIGRAVITY_OAUTH_CLIENT_SECRET",
        ] {
            environment.removeValue(forKey: key)
        }
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        let versionData = try await GeminiCommand.run(path, ["--version"], environment: environment)
        let versionString = String(decoding: versionData, as: UTF8.self)
        guard Self.supportsPrint(versionString) else { throw GeminiUsageError.unsupportedCLI }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("go-codex-bar-gemini-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        // Passive refresh must never open an OAuth browser window.
        for name in ["open", "xdg-open", "browser"] {
            let launcher = directory.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: launcher)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        }
        environment["PATH"] = directory.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        environment["BROWSER"] = directory.appendingPathComponent("browser").path
        // agy 1.5.22+ supports the documented noninteractive `agy usage --json` subcommand.
        let arguments = Self.supportsUsageCommand(versionString)
            ? ["usage", "--json"]
            : ["-p", "/usage", "--output-format", "json"]
        let report = try await GeminiCommand.run(
            path, arguments, timeout: 90, environment: environment, directory: directory)
        return try GeminiUsageParser.parse(report, source: "agy CLI", cliReport: true)
    }

    static func supportsUsageCommand(_ version: String) -> Bool {
        Self.version(version).map { !$0.lexicographicallyPrecedes([1, 5, 22]) } ?? false
    }

    static func supportsPrint(_ version: String) -> Bool {
        Self.version(version).map { !$0.lexicographicallyPrecedes([1, 1, 11]) } ?? false
    }

    private static func version(_ value: String) -> [Int]? {
        guard let range = value.range(of: #"\b\d+\.\d+\.\d+\b"#, options: .regularExpression) else { return nil }
        return value[range].split(separator: ".").compactMap { Int($0) }
    }

    static func environmentToken(_ text: String) -> String? {
        self.capture(#"(?:^|\s)ANTIGRAVITY_SERVER_CSRF_TOKEN=([^\s]+)"#, in: text)
    }

    static func servers(from text: String, uid: uid_t) -> [GeminiLocalServer] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, UInt32(fields[0]) == uid, let pid = Int32(fields[1]), pid > 0 else { return nil }
            let command = String(fields[2])
            let executable = command.components(separatedBy: " --").first ?? command
            let lower = executable.lowercased()
            let languageServer = lower.range(of: #"/language[_-]server(?:[_-][a-z0-9]+)*$"#, options: .regularExpression) != nil
            let kind: GeminiLocalServer.Kind
            if languageServer && (lower.contains("antigravity") || command.contains("--app_data_dir antigravity")) {
                kind = lower.contains("antigravity ide") || command.contains("antigravity-ide") ? .ide : .app
            } else if lower.hasSuffix("/agy") || lower.contains("/antigravity-cli/") { kind = .cli }
            else { return nil }
            func flag(_ name: String) -> String? {
                Self.capture("(?:^|\\s)" + name + #"(?:=|\s+)["']?([^\s"']+)"#, in: command)
            }
            let port = flag("--extension_server_port").flatMap(Int.init).flatMap { (1...65535).contains($0) ? $0 : nil }
            return GeminiLocalServer(pid: pid, kind: kind, csrfToken: flag("--csrf_token"), extensionPort: port,
                                     extensionToken: flag("--extension_server_csrf_token"))
        }
    }

    static func ports(from text: String) -> [Int] {
        Array(Set(text.split(separator: "\n").compactMap { line -> Int? in
            guard line.hasPrefix("n"), let suffix = line.split(separator: ":").last,
                  let port = Int(suffix), (1...65535).contains(port) else { return nil }
            return port
        })).sorted()
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

private final class GeminiLocalSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void)
    {
        guard challenge.protectionSpace.host == "127.0.0.1",
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else { completionHandler(.performDefaultHandling, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}
