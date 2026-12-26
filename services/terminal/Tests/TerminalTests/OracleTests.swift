// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import Testing
import TerminalDiscipline

// What stock's line discipline did, replayed: ../transcript.txt, which tests/oracle/terminal.c
// wrote on stock, through a pseudo-terminal. tests/oracle/terminal.sh records it again.

private func bytes(_ hex: Substring) -> [UInt8] {
    var result: [UInt8] = []
    var rest = hex
    while !rest.isEmpty {
        result.append(UInt8(rest.prefix(2), radix: 16)!)
        rest = rest.dropFirst(2)
    }
    return result
}

private func settings(_ words: [Substring]) -> Termios {
    var termios = Termios(speed: 9600, control: ControlFlag.local)
    termios.input = UInt32(words[1], radix: 16)!
    termios.output = UInt32(words[2], radix: 16)!
    termios.local = UInt32(words[3], radix: 16)!
    termios.characters[ControlCharacter.endOfLine] = UInt8(words[4], radix: 16)!
    termios.characters[ControlCharacter.minimum] = 0
    termios.characters[ControlCharacter.time] = 0
    return termios
}

@Test func asStock() throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("transcript.txt")
    let lines = try String(contentsOf: path, encoding: .utf8).split(separator: "\n")
    #expect(lines.last == "T")
    var line = try Discipline(Termios())
    var expected: [UInt8] = []
    var produced: [UInt8] = []
    var cases = 0, operations = 0, failures = 0
    var history: [String] = []
    var isFailed = false
    var isHeld = false

    func fail(_ what: String) {
        if isFailed { return }
        isFailed = true
        failures += 1
        if failures <= 5 {
            Issue.record("case \(cases): \(what)\n\(history.suffix(14).joined(separator: "\n"))")
        }
    }
    func settle() {
        if expected != produced { fail("output \(produced) and stock's \(expected)") }
        (expected, produced) = ([], [])
    }

    for text in lines {
        let words = text.split(separator: " ", omittingEmptySubsequences: true)
        if words[0] == "E" {
            // What the writes before it left is taken only now.
            if isHeld && !isFailed { produced += drain(&line) }
            isHeld = false
            expected += bytes(words[1])
            continue
        }
        settle()
        history.append(String(text.prefix(120)))
        if words[0] == "C" {
            cases += 1
            line = try Discipline(Termios(speed: 9600, control: ControlFlag.local))
            line.set(settings(words))
            history = [String(text)]
            isFailed = false
            continue
        }
        if isFailed { continue }
        operations += 1
        switch words[0] {
        case "S":
            line.set(settings(words))
        case "I":
            let did = type(&line, bytes(words[1]))
            if did != Int(words[2])! { fail("took \(did)") }
            line.signal = nil
        case "w":
            let did = write(&line, bytes(words[1]))
            if did != Int(words[2])! { fail("wrote \(did)") }
            isHeld = true
            continue
        case "W":
            let did = write(&line, bytes(words[1]))
            if did != Int(words[2])! { fail("wrote \(did)") }
        case "R":
            let got = read(&line, Int(words[1])!)
            let wanted = words[2] == "=" ? (words.count > 3 ? bytes(words[3]) : []) : nil
            if got != wanted { fail("read \(String(describing: got))") }
        case "F":
            if line.available != Int(words[1])! { fail("available \(line.available)") }
        case "X":
            let which = Int(words[1])!
            line.flush(input: which & 1 != 0, output: which & 2 != 0)
        default:
            continue
        }
        produced = drain(&line)
    }
    settle()
    #expect(failures == 0, "\(failures) of \(cases) cases differ")
    #expect(cases > 700 && operations > 10000, "\(cases) cases, \(operations) operations")
}
