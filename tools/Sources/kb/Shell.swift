// SPDX-License-Identifier: BSD-2-Clause
import Foundation

struct Failure: Error { var message: String }

/// Runs a program with our own output, and throws when it fails.
func execute(_ program: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [program] + arguments
    fflush(nil)  // so that our lines keep their place among the program's
    try process.runToEnd {}
    if process.terminationStatus != 0 {
        throw Failure(message: "\(program) \(arguments.joined(separator: " ")) failed")
    }
}

extension Process {
    /// Starts the program and calls `body`, then waits for the program to end.
    /// `waitUntilExit` is not used: it needs a run loop, and off the main thread it can
    /// miss the exit and wait for good.
    func runToEnd<R>(_ body: () -> R) throws -> R {
        let ended = DispatchSemaphore(value: 0)
        terminationHandler = { _ in ended.signal() }
        try run()
        let result = body()
        ended.wait()
        return result
    }
}

struct Captured {
    var output: String
    var succeeded: Bool
}

/// Runs a program and keeps what it writes, standard error included.
func capture(_ program: String, _ arguments: [String]) throws -> Captured {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    // Read before waiting: a full pipe would stop the program for good.
    let data = try process.runToEnd { pipe.fileHandleForReading.readDataToEndOfFile() }
    return Captured(output: String(decoding: data, as: UTF8.self),
                    succeeded: process.terminationReason == .exit && process.terminationStatus == 0)
}
