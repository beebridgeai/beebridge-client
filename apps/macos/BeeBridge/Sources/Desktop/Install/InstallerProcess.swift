import Darwin
import Foundation

struct InstallerProcess: Sendable {
    static let systemEnvironment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]

    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    var timeout: TimeInterval = 30
    var outputLimit = 0

    struct Result: Sendable {
        let status: Int32
        let output: Data
    }

    private enum Failure: Error { case timedOut, outputLimit, pipe }

    func run() async throws -> Result {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let pipe = outputLimit > 0 ? Pipe() : nil
        let reader = pipe?.fileHandleForReading
        if let reader, fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == -1 { throw Failure.pipe }
        defer { try? reader?.close() }
        process.standardOutput = pipe as Any? ?? FileHandle.nullDevice
        try process.run()

        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                try Task.checkCancellation()
                let running = process.isRunning
                if let reader {
                    while true {
                        let count = read(reader.fileDescriptor, &buffer, buffer.count)
                        if count > 0 {
                            guard output.count + count <= outputLimit else { throw Failure.outputLimit }
                            output.append(contentsOf: buffer.prefix(count))
                        } else if count == 0 || errno == EAGAIN || errno == EWOULDBLOCK {
                            break
                        } else if errno != EINTR {
                            throw Failure.pipe
                        }
                    }
                }
                if !running {
                    return Result(status: process.terminationStatus, output: output)
                }
                guard ContinuousClock.now < deadline else { throw Failure.timedOut }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            if process.isRunning, kill(process.processIdentifier, SIGKILL) == 0 {
                // Foundation's synchronous wait can park a cooperative executor after cancellation.
                // Allow the process monitor to reap this child without blocking that executor.
                await Task.detached {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                    while process.isRunning && ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }.value
            }
            throw error
        }
    }
}
