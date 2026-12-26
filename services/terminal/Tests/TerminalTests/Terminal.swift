// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import TerminalDiscipline

// The discipline as a program and a serial line see it, without waits, for the tests.

/// A `read` that does not wait: nil for `EWOULDBLOCK`.
func read(_ line: inout Discipline, _ wanted: Int) -> [UInt8]? {
    var result: [UInt8] = []
    var part = [UInt8](repeating: 0, count: 128)
    var isDone = wanted == 0
    var isStopped = false
    while !isDone && !isStopped {
        var span = part.mutableSpan
        var bytes = span.mutableBytes
        let pass = line.readPass(wanted - result.count, moved: result.count, into: &bytes)
        switch pass {
        case .done(let count), .full(let count): result += part.prefix(count); isDone = true
        case .more(let count):
            result += part.prefix(count)
            isDone = result.count == wanted
        case .wait: isStopped = true
        }
    }
    line.readEnded()
    return isStopped && result.isEmpty ? nil : result
}

/// A `write` that does not wait: how much was taken.
func write(_ line: inout Discipline, _ bytes: [UInt8]) -> Int { line.write(bytes.span.bytes) }

/// Characters from the line, until one is refused: how many were taken.
func type(_ line: inout Discipline, _ bytes: [UInt8]) -> Int {
    for index in bytes.indices where line.receive(bytes[index]) == .refused { return index }
    return bytes.count
}

/// What goes out now.
func drain(_ line: inout Discipline) -> [UInt8] {
    if line.isStopped { return [] }
    let count = line.outputCount
    var result: [UInt8] = []
    for index in 0..<count { result.append(line.outputByte(index)) }
    line.removeOutput(count)
    return result
}
