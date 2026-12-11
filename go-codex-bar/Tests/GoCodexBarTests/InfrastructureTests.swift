import Foundation
import XCTest
@testable import GoCodexBar

final class ProcessRunnerTests: XCTestCase {
    func testCollectsStdoutStderrAndStatus() throws {
        let output = try ProcessRunner.run("/bin/sh", ["-c", "printf out; printf err >&2; exit 3"])
        XCTAssertEqual(output.status, 3)
        XCTAssertEqual(String(decoding: output.stdout, as: UTF8.self), "out")
        XCTAssertEqual(output.errorText, "err")
    }

    func testDrainsLargeOutputOnBothPipesWithoutStalling() throws {
        let output = try ProcessRunner.run(
            "/bin/sh", ["-c", "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2"], timeout: 10)
        XCTAssertEqual(output.stdout.count, 300_000)
        XCTAssertEqual(output.stderr.count, 300_000)
    }

    func testPassesInputThroughStdin() throws {
        let output = try ProcessRunner.run("/bin/cat", [], input: Data("hello".utf8))
        XCTAssertEqual(output.text, "hello")
    }

    func testStopsAChildThatHangs() {
        let start = Date()
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sleep", ["10"], timeout: 0.3)) { error in
            XCTAssertEqual(error as? ProcessRunner.Failure, .timedOut("/bin/sleep"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}

final class SecureFileTests: XCTestCase {
    func testReplacesALooseFileWithAPrivateOneAndLeavesNoTemporaryFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("login.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        try SecureFile.write(Data("new".utf8), to: url)

        XCTAssertEqual(try Data(contentsOf: url), Data("new".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["login.json"])
    }

    func testRejectsEmailsThatAreNotPlainFileNames() {
        XCTAssertTrue(SecureFile.isSafeFileName("me@example.com"))
        for name in ["", ".", "..", "a/b@example.com", "../me@example.com"] {
            XCTAssertFalse(SecureFile.isSafeFileName(name), name)
        }
    }
}

final class KeychainWriteTests: XCTestCase {
    func testSmallValuesGoThroughSecurityStdin() throws {
        let commands = Recorder<String>()
        let keychain = ClaudeCodeKeychain { arguments, input in
            XCTAssertEqual(arguments, ["-i"])
            commands.append(String(decoding: input ?? Data(), as: UTF8.self))
            return .init(status: 0, output: Data())
        }
        try keychain.write(Data("{}".utf8), to: .init(service: "Claude Code-credentials", account: "me"))
        XCTAssertEqual(commands.values.count, 1)
        XCTAssertTrue(commands.values[0].hasSuffix("-X 7b7d\n"))
    }

    func testValuesTooLongForOneSecurityLineAreNeverCutOff() throws {
        var keychain = ClaudeCodeKeychain { _, _ in
            XCTFail("`security -i` would store a cut-off value")
            return .init(status: 0, output: Data())
        }
        let written = Recorder<Data>()
        keychain.writeLarge = { data, service, account in
            XCTAssertEqual(service, "Claude Code-credentials")
            XCTAssertEqual(account, "me")
            written.append(data)
        }
        let large = Data(repeating: 0x41, count: 3000)
        try keychain.write(large, to: .init(service: "Claude Code-credentials", account: "me"))
        XCTAssertEqual(written.values, [large])
    }

    func testHexRoundTrip() {
        let data = Data([0x00, 0x7b, 0xff])
        XCTAssertEqual(data.hexString, "007bff")
        XCTAssertEqual(Data(hex: "007bff"), data)
        XCTAssertNil(Data(hex: "0g"))
        XCTAssertNil(Data(hex: "abc"))
    }
}

final class ClaudeCodeProcessesTests: XCTestCase {
    func testFindsNativeAndNpmClaudeCodeOnly() {
        let ps = """
          101 claude --resume abc
          102 /Users/me/.local/share/claude/versions/2.1.0 --print
          103 node /usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js
          104 /Applications/Claude.app/Contents/MacOS/Claude
          105 vim claude.md
          106 /usr/local/bin/claude
        """
        XCTAssertEqual(ClaudeCodeProcesses.claudeCodePIDs(psOutput: ps), [101, 102, 103, 106])
    }
}

@MainActor
final class AsyncCoordinationTests: XCTestCase {
    func testCallersDuringARunShareItAndFreshCallersGetOneMoreRun() async {
        let refresh = SerialRefresh()
        var runs = 0
        let work: @MainActor () async -> Void = {
            runs += 1
            try? await Task.sleep(for: .milliseconds(50))
        }
        let first = Task { await refresh.run(work) }
        await Self.waitUntilRunning(refresh)
        await refresh.run(work)
        await first.value
        XCTAssertEqual(runs, 1)

        let second = Task { await refresh.run(work) }
        await Self.waitUntilRunning(refresh)
        await refresh.run(fresh: true, work)
        await second.value
        XCTAssertEqual(runs, 3)
        XCTAssertFalse(refresh.isRunning)
    }

    private static func waitUntilRunning(_ refresh: SerialRefresh) async {
        while !refresh.isRunning { await Task.yield() }
    }

    func testLockRunsHoldersOneAtATime() async {
        let lock = AsyncLock()
        var inside = 0
        var most = 0
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { @MainActor in
                    await lock.withLock {
                        inside += 1
                        most = max(most, inside)
                        try? await Task.sleep(for: .milliseconds(10))
                        inside -= 1
                    }
                }
            }
        }
        XCTAssertEqual(most, 1)
    }
}

final class CodexAuthMergeTests: XCTestCase {
    func testRenewedTokensKeepFieldsAuthFileDoesNotModel() throws {
        let existing = Data(#"""
        {"auth_mode":"chatgpt","extra":{"keep":true},
         "tokens":{"id_token":"old-id","access_token":"old","refresh_token":"old-r","account_id":"acct","other":"x"}}
        """#.utf8)
        let renewed = AuthFile(
            authMode: "chatgpt", openAIAPIKey: nil,
            tokens: AuthTokens(idToken: "new-id", accessToken: "new", refreshToken: "new-r", accountID: "acct"),
            lastRefresh: "2026-12-11T00:00:00Z")

        let merged = try XCTUnwrap(JSONSerialization.jsonObject(with: AuthStore.merging(renewed, into: existing)) as? [String: Any])
        XCTAssertEqual((merged["extra"] as? [String: Any])?["keep"] as? Bool, true)
        let tokens = try XCTUnwrap(merged["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, "new")
        XCTAssertEqual(tokens["refresh_token"] as? String, "new-r")
        XCTAssertEqual(tokens["other"] as? String, "x")
        XCTAssertEqual(merged["last_refresh"] as? String, "2026-12-11T00:00:00Z")
    }
}

final class OAuthErrorBodyTests: XCTestCase {
    func testReadsEveryErrorShape() {
        XCTAssertEqual(OAuthErrorBody.code(from: Data(#"{"error":"Invalid_Grant"}"#.utf8)), "invalid_grant")
        XCTAssertEqual(OAuthErrorBody.code(from: Data(#"{"error":{"code":"refresh_token_reused"}}"#.utf8)),
                       "refresh_token_reused")
        XCTAssertEqual(OAuthErrorBody.code(from: Data(#"{"error":{"type":"invalid_grant"}}"#.utf8)), "invalid_grant")
        XCTAssertEqual(OAuthErrorBody.code(from: Data(#"{"code":"x"}"#.utf8)), "x")
        XCTAssertNil(OAuthErrorBody.code(from: Data("not json".utf8)))
    }
}

/// Collects values from `@Sendable` callbacks.
private final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    var values: [Value] { self.lock.withLock { self.stored } }
    func append(_ value: Value) { self.lock.withLock { self.stored.append(value) } }
}
