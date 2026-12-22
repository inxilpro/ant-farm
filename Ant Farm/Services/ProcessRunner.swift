//
//  ProcessRunner.swift
//  Ant Farm
//

import Foundation

nonisolated struct ProcessResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data

    var output: String { String(decoding: stdout, as: UTF8.self) }
    var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
}

/// Runs short-lived helper commands (ansible-inventory, --list-tags, …) and collects their output.
nonisolated enum ProcessRunner {
    @concurrent
    static func run(
        _ executable: URL,
        arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> ProcessResult {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        if let environment {
            process.environment = environment
        }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        // Cancelling the task stops the process, such as when Find Best Tags is cancelled.
        let box = ProcessBox(process)
        return try await withTaskCancellationHandler {
            try await wait(for: box, stdout: stdout, stderr: stderr, timeout: timeout)
        } onCancel: {
            box.cancel()
        }
    }

    private static func wait(for box: ProcessBox, stdout: Pipe, stderr: Pipe, timeout: TimeInterval?) async throws -> ProcessResult {
        let process = box.process
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try box.start()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if process.isRunning { process.terminate() }
                    }
                }

                // Drain stderr on another thread so a full pipe can't stall the child.
                let errorBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errorBox.data = stderr.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let out = stdout.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()

                continuation.resume(returning: ProcessResult(
                    status: process.terminationStatus,
                    stdout: out,
                    stderr: errorBox.data
                ))
            }
        }
    }
}

private nonisolated final class DataBox: @unchecked Sendable {
    var data = Data()
}

/// The process, and whether its task was cancelled, so a cancel that comes before the
/// process starts still stops it.
private nonisolated final class ProcessBox: @unchecked Sendable {
    let process: Process
    private let lock = NSLock()
    private var cancelled = false

    init(_ process: Process) { self.process = process }

    func start() throws {
        try lock.withLock {
            try process.run()
            if cancelled { process.terminate() }
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if process.isRunning { process.terminate() }
        }
    }
}
