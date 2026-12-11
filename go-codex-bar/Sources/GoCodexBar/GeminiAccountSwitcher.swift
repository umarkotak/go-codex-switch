import AppKit
import Foundation

@MainActor
struct GeminiAppController {
    static let bundleIdentifier = "com.google.antigravity"

    func stop() async throws {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier) {
            app.terminate()
        }
        let deadline = Date().addingTimeInterval(5)
        while self.isRunning {
            guard Date() < deadline else { throw GeminiAuthError.appDidNotQuit }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func launch() async throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleIdentifier) else {
            throw GeminiAuthError.appDidNotStart
        }
        try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        let deadline = Date().addingTimeInterval(5)
        while !self.isRunning {
            guard Date() < deadline else { throw GeminiAuthError.appDidNotStart }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private var isRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).contains { !$0.isTerminated }
    }
}

/// Stops the app before changing its native profile and verifies the relaunched server before success.
enum GeminiAccountSwitcher {
    static func switchAccount(
        to email: String, from expectedEmail: String?, store: GeminiAuthStore,
        stop: () async throws -> Void, launch: () async throws -> Void,
        verify: (String) async throws -> Void) async throws
    {
        let target = try await Task.detached { try store.saved(email: email) }.value
        let before = try await Task.detached(operation: { try store.current() }).value
        guard before?.email == expectedEmail?.lowercased() else { throw GeminiAuthError.identityMismatch }
        if let before { try await Task.detached { try store.save(before) }.value }
        try await stop()
        let outgoing: GeminiCredentialProfile?
        do {
            let latest = try await Task.detached(operation: { try store.current() }).value
            guard latest?.email == before?.email else { throw GeminiAuthError.loginChanged }
            outgoing = latest
            if let latest { try await Task.detached { try store.save(latest) }.value }
        } catch {
            try? await launch()
            throw error
        }
        do {
            try await Task.detached { try store.activate(target, replacing: outgoing) }.value
            try await launch()
            try await verify(target.email)
            guard let refreshed = try await Task.detached(operation: { try store.current() }).value,
                  refreshed.email == target.email else { throw GeminiAuthError.identityMismatch }
            try await Task.detached { try store.save(refreshed) }.value
        } catch GeminiAuthError.loginChanged {
            try? await launch()
            throw GeminiAuthError.loginChanged
        } catch {
            // A concurrent sign-in is authoritative. Never overwrite a third account during recovery.
            let current: GeminiCredentialProfile?
            do { current = try await Task.detached(operation: { try store.current() }).value }
            catch { throw GeminiAuthError.recoveryFailed }
            guard current?.email == target.email || current?.email == outgoing?.email else {
                throw GeminiAuthError.loginChanged
            }
            do {
                try await stop()
                let stopped = try await Task.detached(operation: { try store.current() }).value
                guard stopped?.email == current?.email else { throw GeminiAuthError.loginChanged }
                if let stopped, stopped.email == target.email {
                    try await Task.detached { try store.save(stopped) }.value
                }
                let original = stopped?.email == outgoing?.email ? stopped : outgoing
                if original?.nativeData != stopped?.nativeData {
                    try await Task.detached { try store.activate(original, replacing: stopped) }.value
                }
                try await launch()
                if let original { try await verify(original.email) }
            } catch GeminiAuthError.loginChanged { throw GeminiAuthError.loginChanged }
            catch { throw GeminiAuthError.recoveryFailed }
            throw GeminiAuthError.restored
        }
    }
}
