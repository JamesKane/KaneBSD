// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
import TerminalDiscipline

// Random input and random changes of the flags, against two models that are written from
// the manual (termios(4)) and not from the code.

private struct Random {
    var state: UInt64
    mutating func below(_ limit: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(limit))
    }
}

/// What a program can read, and the line that is being typed. In canonical mode `\n` and
/// `VEOF` end a line, and `VEOF` is not given to the reader.
private struct Model {
    var canonical = true
    var queue: [UInt8] = []
    var line: [UInt8] = []

    mutating func type(_ c: UInt8) {
        if !canonical { return queue.append(c) }
        switch c {
        case 0x7f: _ = line.popLast()
        case 0x15: line = []
        case 0x17:
            while line.last == 0x20 { line.removeLast() }
            while let last = line.last, last != 0x20 { line.removeLast() }
        case 0x04, 0x0a:
            queue += line + [c]
            line = []
        default: line.append(c)
        }
    }

    mutating func setCanonical(_ now: Bool) {
        canonical = now
        if !now {
            // What was being typed can be read.
            queue += line
            line = []
        } else {
            // What is after the last end of a line is being typed again.
            let cut = (queue.lastIndex { $0 == 0x0a || $0 == 0x04 }).map { $0 + 1 } ?? 0
            line = Array(queue[cut...])
            queue = Array(queue[..<cut])
        }
    }

    /// A `read` of all there is that does not wait: nil when it would.
    mutating func read() -> [UInt8]? {
        if !canonical {
            defer { queue = [] }
            return queue.isEmpty ? nil : queue
        }
        guard let end = queue.firstIndex(where: { $0 == 0x0a || $0 == 0x04 }) else { return nil }
        let result = Array(queue[..<(queue[end] == 0x0a ? end + 1 : end)])
        queue.removeFirst(end + 1)
        return result
    }
}

/// The characters that the model knows.
private let alphabet: [UInt8] = [0x61, 0x62, 0x63, 0x20, 0x20, 0x0a, 0x7f, 0x15, 0x17, 0x04]

/// Short lines, so that nothing crosses one of stock's blocks, and each `read` is for all
/// that is there: what a partial read leaves is the recorded cases' to check.
@Test func linesAgainstAModel() throws {
    var random = Random(state: 0x6b616e65)
    for round in 0..<3000 {
        var line = try Discipline(Termios(speed: 9600))
        var model = Model()
        var history: [String] = []
        // Echo goes on, and its queue must not matter.
        for _ in 0..<60 {
            switch random.below(10) {
            case 0:
                var termios = line.termios
                let canonical = !model.canonical
                if canonical { termios.local |= LocalFlag.canonical } else { termios.local &= ~LocalFlag.canonical }
                termios.local ^= random.below(2) == 0 ? LocalFlag.echo : LocalFlag.echoControl
                line.set(termios)
                model.setCanonical(canonical)
                history.append("canonical \(canonical)")
            case 1, 2:
                let expected = model.read()
                let got = read(&line, 1000)
                history.append("read")
                #expect(got == expected, "round \(round): \(history)")
                if got != expected { return }
            default:
                let c = alphabet[random.below(alphabet.count)]
                #expect(line.receive(c) == .taken)
                model.type(c)
                history.append("type \(c)")
            }
            _ = drain(&line)
        }
    }
}

/// A screen of one line: what the echo of typing does to it, and what rubbing out leaves.
private struct Screen {
    var cells: [UInt8] = []
    var column = 0
    mutating func show(_ bytes: [UInt8]) {
        for c in bytes {
            switch c {
            case 8: column -= 1
            case 13: column = 0
            case 10: (cells, column) = ([], 0)
            // A byte that goes on a character takes no column of its own.
            case 0x80...0xbf: break
            case 9:
                let next = (column / 8 + 1) * 8
                while cells.count < next { cells.append(0x20) }
                column = next
            default:
                while cells.count <= column { cells.append(0x20) }
                cells[column] = c
                column += 1
            }
        }
    }
    var shown: [UInt8] {
        var result = cells
        while result.last == 0x20 { result.removeLast() }
        return result
    }
}

/// After a prompt of any length, any characters and as many erasures leave the screen and
/// the cursor as they were: tabs, `^X` and characters of several bytes too. Not a tab with a
/// character of several bytes before it: stock measures a tab by counting bytes, so it
/// leaves the cursor wrong there, and we do as it does.
@Test func rubbingOutLeavesTheScreenAsItWas() throws {
    var random = Random(state: 0x7469637a)
    let typed: [[UInt8]] = [[0x61], [0x20], [0x09], [0x01], [0x1b], [0x7a], [0xc3, 0xa9], [0x2e]]
    for round in 0..<3000 {
        var line = try Discipline(Termios(speed: 9600))
        var screen = Screen()
        let prompt = [UInt8](repeating: 0x3e, count: random.below(20))
        _ = write(&line, prompt)
        screen.show(drain(&line))
        let before = (screen.shown, screen.column)
        var marks: [([UInt8], Int)] = []
        var chosen: [[UInt8]] = []
        let without: [UInt8] = round % 2 == 0 ? [0x09] : [0xc3, 0xa9]
        for _ in 0..<1 + random.below(12) {
            marks.append((screen.shown, screen.column))
            var character = typed[random.below(typed.count)]
            if character == without { character = [0x61] }
            chosen.append(character)
            _ = type(&line, character)
            screen.show(drain(&line))
        }
        while let mark = marks.popLast() {
            _ = line.receive(0x7f)
            screen.show(drain(&line))
            #expect(screen.shown == mark.0 && screen.column == mark.1, "round \(round): \(chosen), at \(marks.count)")
            if screen.shown != mark.0 || screen.column != mark.1 { return }
        }
        #expect(screen.shown == before.0 && screen.column == before.1)
    }
}
