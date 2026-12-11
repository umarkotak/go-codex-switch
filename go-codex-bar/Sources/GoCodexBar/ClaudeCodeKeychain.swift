import Foundation
import Security

/// Claude Code on macOS keeps its OAuth login in the login Keychain as a generic password named
/// `Claude Code-credentials` (plus a suffixed name per `CLAUDE_CONFIG_DIR`). The value is the same JSON as
/// `~/.claude/.credentials.json`. Claude Code writes these items with `/usr/bin/security`, so reading them
/// through the same tool normally needs no Keychain prompt.
struct ClaudeCodeKeychain: Sendable {
    static let servicePrefix = "Claude Code-credentials"

    struct Item: Sendable, Equatable {
        let service: String
        let account: String?

        var isDefault: Bool { self.service == ClaudeCodeKeychain.servicePrefix }
    }

    struct CommandResult: Sendable {
        let status: Int32
        let output: Data
    }

    typealias Runner = @Sendable (_ arguments: [String], _ input: Data?) -> CommandResult

    let run: Runner

    init(run: @escaping Runner = ClaudeCodeKeychain.runSecurity) {
        self.run = run
    }

    /// Every Claude Code credential item, default first.
    func items(servicePrefix: String = Self.servicePrefix) -> [Item] {
        let result = self.run(["dump-keychain"], nil)
        guard result.status == 0 else { return [] }
        return Self.parseItems(String(decoding: result.output, as: UTF8.self), servicePrefix: servicePrefix)
    }

    func read(_ item: Item) -> Data? {
        var arguments = ["find-generic-password", "-s", item.service]
        if let account = item.account, !account.isEmpty {
            arguments += ["-a", account]
        }
        arguments.append("-w")
        let result = self.run(arguments, nil)
        guard result.status == 0 else { return nil }
        let text = String(decoding: result.output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // `security -w` prints non-printable values as hex.
        if !text.hasPrefix("{"), let decoded = Self.hexDecoded(text) { return decoded }
        return Data(text.utf8)
    }

    /// Replaces the item's value, creating it when missing. The value goes to `security` through stdin, never the
    /// command line, where other users could read it with `ps`.
    ///
    /// `security -i` reads at most 4095 bytes per line and runs a longer line in pieces, which would store a cut-off
    /// value. Values that do not fit are written through the Security framework instead; macOS may then ask once
    /// to allow access to the item.
    func write(_ data: Data, to item: Item) throws {
        let account = item.account ?? NSUserName()
        let command = "add-generic-password -U -a \(Self.quoted(account)) -s \(Self.quoted(item.service)) -X \(data.hexString)\n"
        if command.utf8.count < Self.interactiveLineLimit {
            let result = self.run(["-i"], Data(command.utf8))
            guard result.status == 0 else { throw KeychainWriteError(service: item.service, status: result.status) }
            return
        }
        try self.writeLarge(data, item.service, account)
    }

    /// The longest line `security -i` runs as one command.
    static let interactiveLineLimit = 4096

    var writeLarge: @Sendable (_ data: Data, _ service: String, _ account: String) throws -> Void = { data, service, account in
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainWriteError(service: service, status: status) }
    }

    static func parseItems(_ dump: String, servicePrefix: String = Self.servicePrefix) -> [Item] {
        var items: [Item] = []
        var service: String?
        var account: String?
        var isGenericPassword = false

        func flush() {
            if isGenericPassword, let service, service.hasPrefix(servicePrefix) {
                let item = Item(service: service, account: account)
                if !items.contains(item) { items.append(item) }
            }
            service = nil
            account = nil
            isGenericPassword = false
        }

        for rawLine in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("keychain:") {
                flush()
            } else if line.hasPrefix("class:") {
                isGenericPassword = line.contains("\"genp\"")
            } else if let value = Self.blobAttribute("svce", in: line) {
                service = value
            } else if let value = Self.blobAttribute("acct", in: line) {
                account = value
            }
        }
        flush()
        return items.sorted { lhs, rhs in
            lhs.isDefault != rhs.isDefault ? lhs.isDefault : lhs.service < rhs.service
        }
    }

    /// `"svce"<blob>="Claude Code-credentials"` -> `Claude Code-credentials`. Hex-only blobs are skipped.
    private static func blobAttribute(_ name: String, in line: String) -> String? {
        let prefix = "\"\(name)\"<blob>=\""
        guard line.hasPrefix(prefix), line.hasSuffix("\""), line.count > prefix.count else { return nil }
        return String(line.dropFirst(prefix.count).dropLast())
    }

    private static func hexDecoded(_ text: String) -> Data? {
        Data(hex: text.hasPrefix("0x") ? String(text.dropFirst(2)) : text)
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    @Sendable
    static func runSecurity(arguments: [String], input: Data?) -> CommandResult {
        guard let output = try? ProcessRunner.run("/usr/bin/security", arguments, input: input) else {
            return CommandResult(status: -1, output: Data())
        }
        return CommandResult(status: output.status, output: output.stdout)
    }
}

struct KeychainWriteError: LocalizedError, Equatable {
    let service: String
    let status: Int32

    var errorDescription: String? {
        "Could not update the Keychain item \"\(self.service)\" (status \(self.status))."
    }
}

extension Data {
    var hexString: String { self.map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
