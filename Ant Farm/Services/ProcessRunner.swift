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
            try await wait(for: box.process, stdout: stdout, stderr: stderr, timeout: timeout)
        } onCancel: {
            if box.process.isRunning { box.process.terminate() }
        }
    }

    private static func wait(for process: Process, stdout: Pipe, stderr: Pipe, timeout: TimeInterval?) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try process.run()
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

private nonisolated final class ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}
