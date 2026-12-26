// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Signals
import Testing
import TerminalDiscipline

// What the recorded cases cannot show (a pseudo-terminal without a session shows no signal,
// and nothing drops its output), taken from `tty_ttydisc.c` and `tty.c`.

private func terminal(_ change: (inout Termios) -> Void = { _ in }) throws -> Discipline {
    var termios = Termios(speed: 9600)
    change(&termios)
    return try Discipline(termios)
}

private func text(_ string: String) -> [UInt8] { Array(string.utf8) }

@Test func theDefaults() {
    let termios = Termios()
    #expect(termios.input == 0x6b02 && termios.output == 3 && termios.control == 0x4b00 && termios.local == 0x5cb)
    #expect(termios.inputSpeed == 9600 && termios.outputSpeed == 9600)
}

@Test func signalCharacters() throws {
    let cases: [(UInt8, Signal)] = [(3, .interrupt), (0x1c, .quit), (0x1a, .terminalStop), (0x14, .information)]
    for (character, signal) in cases {
        var line = try terminal()
        _ = type(&line, text("ab\rcd"))
        _ = drain(&line)
        line.isStopped = true
        let got1 = line.receive(character)
        #expect(got1 == .taken)
        let got2 = line.signal
        #expect(got2 == signal)
        let got3 = line.isStopped
        #expect(!got3, "a signal starts the output again")
        // `^T` flushes nothing and echoes nothing; the others flush both queues, then echo.
        if signal == .information {
            let got4 = line.available
            #expect(got4 == 3)
            let got5 = drain(&line).isEmpty
            #expect(got5)
        } else {
            let got6 = line.available
            #expect(got6 == 0)
            let got7 = drain(&line)
            #expect(got7 == [0x5e, character + 0x40])
            let got8 = read(&line, 8)
            #expect(got8 == nil)
        }
    }
}

@Test func signalsKeepTheQueuesWithNoFlush() throws {
    var line = try terminal { $0.local |= LocalFlag.noFlush }
    _ = type(&line, text("ab\r"))
    let got9 = line.receive(3)
    #expect(got9 == .taken)
    let got10 = line.signal
    #expect(got10 == .interrupt)
    let got11 = line.available
    #expect(got11 == 3)
    let got12 = drain(&line)
    #expect(got12 == text("ab\r\n^C"))
}

@Test func noSignalWithoutTheFlagOrTheCharacter() throws {
    var line = try terminal { $0.local &= ~LocalFlag.signals }
    _ = type(&line, [3, 0x1c, 0x1a])
    let got13 = line.signal
    #expect(got13 == nil)
    var other = try terminal { $0.characters[ControlCharacter.interrupt] = ControlCharacter.disabled }
    _ = type(&other, [3, 0xff])
    let got14 = other.signal
    #expect(got14 == nil)
}

@Test func literalNextTakesTheSignalCharacter() throws {
    var line = try terminal()
    _ = type(&line, [0x16, 3, 0x16, 13, 13])
    let got15 = line.signal
    #expect(got15 == nil)
    let got16 = read(&line, 8)
    #expect(got16 == [3, 13, 10])
}

@Test func aFullQueueSendsStopAndStartAndRefuses() throws {
    var line = try terminal {
        $0.input = InputFlag.sendStartStop | InputFlag.returnToNewline
        $0.local = LocalFlag.canonical
    }
    _ = type(&line, text("first\r"))
    let more = type(&line, [UInt8](repeating: 0x61, count: 4000))
    let got17 = more
    #expect(got17 == 1920 - 6)
    let got18 = line.inputBlocked
    #expect(got18)
    let got19 = drain(&line)
    #expect(got19 == [0x13])
    let got20 = read(&line, 100)
    #expect(got20 == text("first\n"))
    let got21 = line.inputBlocked
    #expect(!got21)
    let got22 = drain(&line)
    #expect(got22 == [0x11])
}

@Test func rubbingOutAWideCharacter() throws {
    var line = try terminal()
    _ = type(&line, text("a\u{4e2d}é\u{301}"))
    _ = drain(&line)
    _ = line.receive(0x7f)
    // A combining mark takes no column.
    let got23 = drain(&line).isEmpty
    #expect(got23)
    _ = line.receive(0x7f)
    let got24 = drain(&line)
    #expect(got24 == text("\u{8} \u{8}"))
    _ = line.receive(0x7f)
    let got25 = drain(&line)
    #expect(got25 == text("\u{8}\u{8}  \u{8}\u{8}"))
    _ = line.receive(13)
    let got26 = read(&line, 8)
    #expect(got26 == text("a\n"))
}

@Test func timedReadsTakeOneByteWithoutAMinimum() throws {
    var line = try terminal {
        $0.local = 0
        $0.characters[ControlCharacter.minimum] = 0
        $0.characters[ControlCharacter.time] = 1
    }
    var buffer = [UInt8](repeating: 0, count: 128)
    var span = buffer.mutableSpan
    var bytes = span.mutableBytes
    let got27 = line.readPass(4, moved: 0, into: &bytes)
    #expect(got27 == .wait)
    let got28 = line.readPass(4, moved: 1, into: &bytes)
    #expect(got28 == .done(0))
}
