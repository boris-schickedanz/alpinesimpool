import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public struct CommandOutput: Sendable {
    public var stdout: String
    public var stderr: String
    public var status: Int32
    public init(stdout: String, stderr: String, status: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
    }
}

public protocol CommandRunner: AnyObject {
    func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> CommandOutput
}

public final class FoundationRunner: CommandRunner {
    public init() {}

    /// Both pipes are drained while the child runs. A child that writes more
    /// than a pipe holds (64 KB) blocks until somebody reads, so waiting for
    /// exit first would never return.
    public func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> CommandOutput {
        let process = Process()
        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }
        let out = Pipe()
        let err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        let stdout = Drain(out)
        let stderr = Drain(err)
        defer {
            stdout.cancel()
            stderr.cancel()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 5) == .timedOut {
                _ = kill(process.processIdentifier, SIGKILL)
                // The next command must not meet this one still at work.
                _ = exited.wait(timeout: .now() + 5)
            }
            let command = ([executable] + arguments).joined(separator: " ")
            throw PoolError.failed("\(command) timed out after \(Int(timeout)) s")
        }
        guard let outText = stdout.text(within: 10), let errText = stderr.text(within: 10) else {
            throw PoolError.failed("\(executable) exited but left its output open")
        }
        return CommandOutput(stdout: outText, stderr: errText, status: process.terminationStatus)
    }

    /// Reads a pipe to its end, or until cancelled: a process that outlives the
    /// child can hold the pipe open forever.
    private final class Drain {
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var data = Data()
        private var cancelled = false

        init(_ pipe: Pipe) {
            Thread.detachNewThread { [self] in
                let handle = pipe.fileHandleForReading
                var buffer = [UInt8](repeating: 0, count: 65536)
                while !isCancelled {
                    var item = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&item, 1, 200)
                    if ready == 0 || ready < 0 && errno == EINTR { continue }
                    let count = read(handle.fileDescriptor, &buffer, buffer.count)
                    if count < 0, errno == EINTR { continue }
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                done.signal()
            }
        }

        private var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        func text(within seconds: TimeInterval) -> String? {
            guard done.wait(timeout: .now() + seconds) == .success else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
