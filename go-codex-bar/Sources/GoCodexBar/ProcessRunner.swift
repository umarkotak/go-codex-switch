import Foundation

/// Runs a child process to completion and collects its output. Both pipes are drained while it runs, so a chatty
/// child never stalls on a full pipe, and an optional timeout stops a child that hangs.
///
/// This blocks the calling thread; call it from a detached task, never from the main actor.
enum ProcessRunner {
    struct Output: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data

        var succeeded: Bool { self.status == 0 }

        /// stdout, or stderr when stdout is empty, as trimmed text.
        var text: String {
            String(decoding: self.stdout.isEmpty ? self.stderr : self.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var errorText: String {
            String(decoding: self.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    enum Failure: LocalizedError, Equatable {
        case launch(String)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case let .launch(message): message
            case let .timedOut(executable): "\(executable) did not finish in time."
            }
        }
    }

    static func run(
        _ executable: String,
        _ arguments: [String],
        input: Data? = nil,
        timeout: TimeInterval? = 30) throws -> Output
    {
        // Writing to a child that already exited must fail the write, not kill this app.
        _ = self.ignoreBrokenPipes
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let stdin = input == nil ? nil : Pipe()
        process.standardInput = stdin ?? FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw Failure.launch("Could not run \(executable): \(error.localizedDescription)")
        }
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()

        let readers = DispatchGroup()
        let collected = Collected()
        for (index, pipe) in [stdout, stderr].enumerated() {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                collected.set(index, pipe.fileHandleForReading.readDataToEndOfFile())
                readers.leave()
            }
        }
        if let input, let stdin {
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
        }

        let deadline: DispatchTime = timeout.map { .now() + $0 } ?? .distantFuture
        if exited.wait(timeout: deadline) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
            }
            throw Failure.timedOut(executable)
        }
        // A grandchild that inherited a pipe could keep it open; do not wait on it forever.
        _ = readers.wait(timeout: .now() + 2)
        return Output(status: process.terminationStatus, stdout: collected.get(0), stderr: collected.get(1))
    }

    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()

    /// stdout and stderr, filled in from two reader threads.
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = [Data(), Data()]

        func set(_ index: Int, _ value: Data) { self.lock.withLock { self.data[index] = value } }
        func get(_ index: Int) -> Data { self.lock.withLock { self.data[index] } }
    }
}
