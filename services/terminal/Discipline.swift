// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Signals

// The line discipline of a terminal as a value: stock's `tty_ttydisc.c`, and what of `tty.c`
// changes only the terminal. It knows no lock, no wait and no process. Characters arrive by
// `receive`, a program's leave by `write`, what goes out is taken from `output`, and a signal
// that the foreground group is to have is left in `signal` for the caller to post.

/// What became of an arriving character.
public enum Received: Equatable, Sendable {
    case taken
    /// There is no room. It is to be given again once `inputBlocked` is false.
    case refused
}

/// What a `read` does after one pass.
public enum ReadPass: Equatable, Sendable {
    /// These bytes, and the call is done: a line has ended, or there is no more and enough
    /// has come.
    case done(Int)
    /// These bytes, which are all that was wanted.
    case full(Int)
    /// These bytes, and another pass.
    case more(Int)
    /// Nothing is there, and the call is to wait for it.
    case wait
}

/// Characters that `c_cc` cannot change.
private let tab: UInt8 = 9, newline: UInt8 = 10, carriageReturn: UInt8 = 13, backspace: UInt8 = 8
/// `^D`, which `ONOEOT` drops.
private let endOfText: UInt8 = 4

private func isControl(_ c: UInt8) -> Bool { c == 0x7f || c < 0x20 }
/// Echoed with what output processing does.
private func isProcessed(_ c: UInt8, _ quoted: Bool) -> Bool {
    !quoted && (c == backspace || c == tab || c == newline || c == carriageReturn)
}
/// Echoed as `^X`.
private func isCaret(_ c: UInt8, _ quoted: Bool) -> Bool { c == 0x7f || (c < 0x20 && (quoted || (c != tab && c != newline))) }
private func isWhite(_ c: UInt8) -> Bool { c == 0x20 || c == tab }
private func isLetterOrDigit(_ c: UInt8) -> Bool {
    (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a)
}

public struct Discipline: ~Copyable {
    public private(set) var termios: Termios
    public var windowSize = WindowSize()
    private var input: InputQueue
    private var output: OutputQueue
    /// Where the cursor is, and where it was after the last output of a program. Unsigned,
    /// and it wraps, as stock's does.
    public private(set) var column: UInt32 = 0
    private var writeColumn: UInt32 = 0
    /// `^S` or `TIOCSTOP`: nothing goes out.
    public var isStopped = false
    /// `VLNEXT` has arrived.
    private var isLiteral = false
    /// Stock's `TF_HIWAT_IN`: a character was refused.
    public private(set) var inputBlocked = false
    public var outputCount: Int { output.count }
    /// Stock's low watermark: a writer that found the queue full goes on once nine tenths
    /// of it are free.
    public var outputHasRoomAgain: Bool { output.bytesLeft >= output.capacity * 9 / 10 }
    /// What the foreground group is to have. The caller takes it.
    public var signal: Signal? = nil

    public init(_ termios: Termios, inputCapacity: Int, outputCapacity: Int) throws(Errno) {
        let input = try InputQueue(capacity: inputCapacity)
        let output = try OutputQueue(capacity: outputCapacity)
        self.termios = termios
        self.input = input
        self.output = output
    }

    /// With the queues that stock would give these speeds.
    public init(_ termios: Termios) throws(Errno) {
        try self.init(
            termios, inputCapacity: queueCapacity(speed: termios.inputSpeed, block: InputQueue.block),
            outputCapacity: queueCapacity(speed: termios.outputSpeed, block: OutputQueue.block))
    }

    private func isOn(_ flag: UInt32) -> Bool { termios.local & flag != 0 }
    private func inputIsOn(_ flag: UInt32) -> Bool { termios.input & flag != 0 }
    private func outputIsOn(_ flag: UInt32) -> Bool { termios.output & flag != 0 }

    /// Whether `c` is the character in `c_cc` at `place`.
    private func isCharacter(_ place: Int, _ c: UInt8) -> Bool {
        let wanted = termios.characters[place]
        return wanted != ControlCharacter.disabled && wanted == c
    }

    /// Ends a line for who reads in canonical mode: `\n`, `VEOF` or `VEOL`, and NUL, which
    /// stock's `strchr` finds at the end of its list of them. A NUL that arrives does not end
    /// the line by itself (`store`), so this shows only for one that a later end follows, or
    /// one that was there when the mode changed.
    private static func isBreak(_ c: UInt8, _ end: UInt8, _ line: UInt8) -> Bool {
        c == 0 || c == newline || (end != ControlCharacter.disabled && c == end) || (line != ControlCharacter.disabled && c == line)
    }

    // MARK: Output

    @discardableResult
    private mutating func send(_ text: StaticString, _ count: Int) -> Bool {
        output.writeWhole(text.bytes.extracting(0..<count))
    }

    /// One control character with `OPOST`. False: there is no room.
    private mutating func process(_ c: UInt8) -> Bool {
        switch c {
        case endOfText:
            if outputIsOn(OutputFlag.dropEndOfText) { return true }
            return output.writeWhole(c)
        case backspace:
            if !output.writeWhole(c) { return false }
            if column > 0 { column -= 1 }
            return true
        case tab:
            let count = 8 - (column & 7)
            let isDone = outputIsOn(OutputFlag.expandTabs) ? send("        ", Int(count)) : output.writeWhole(c)
            if !isDone { return false }
            column &+= count
            return true
        case newline:
            let isDone = outputIsOn(OutputFlag.newlineToBoth) ? send("\r\n", 2) : output.writeWhole(c)
            if !isDone { return false }
            if outputIsOn(OutputFlag.newlineToBoth | OutputFlag.newlineReturns) { atColumnZero() }
            return true
        case carriageReturn:
            var c = c
            if outputIsOn(OutputFlag.returnToNewline) { c = newline }
            if outputIsOn(OutputFlag.noReturnAtColumnZero) && column == 0 { return true }
            if !output.writeWhole(c) { return false }
            atColumnZero()
            return true
        default:
            return output.writeWhole(c)
        }
    }

    private mutating func atColumnZero() {
        (column, writeColumn) = (0, 0)
        input.markReprint()
    }

    /// What a program writes. Returns how much of it was taken: less than all when the queue
    /// is full.
    public mutating func write(_ bytes: RawSpan) -> Int {
        var at = 0
        while at < bytes.byteCount {
            if isOn(LocalFlag.discardOutput) { return bytes.byteCount }
            var plain = bytes.byteCount - at
            if outputIsOn(OutputFlag.process) {
                plain = 0
                while at + plain < bytes.byteCount && !isControl(bytes.load(fromByteOffset: at + plain, as: UInt8.self)) {
                    plain += 1
                }
            }
            if plain == 0 {
                if !process(bytes.load(fromByteOffset: at, as: UInt8.self)) { break }
                at += 1
                writeColumn = column
                input.markReprint()
            } else {
                let taken = output.write(bytes.extracting(at..<at + plain))
                at += taken
                column &+= UInt32(truncatingIfNeeded: taken)
                writeColumn = column
                input.markReprint()
                if taken != plain { break }
            }
        }
        return at
    }

    // MARK: Echo

    private mutating func echoAlways(_ c: UInt8, _ quoted: Bool) {
        if isOn(LocalFlag.discardOutput) { return }
        if outputIsOn(OutputFlag.process) && isProcessed(c, quoted) {
            _ = process(c)
        } else if isOn(LocalFlag.echoControl) && isCaret(c, quoted) {
            var text = InlineArray<4, UInt8>(repeating: backspace)
            text[0] = 0x5e
            text[1] = c == 0x7f ? 0x3f : c &+ 0x40
            let elements = text.span
            // The end of a file is shown, and the cursor goes back over it.
            if !quoted && isCharacter(ControlCharacter.endOfFile, c) {
                output.writeWhole(elements.bytes)
            } else {
                column &+= 2
                output.writeWhole(elements.bytes.extracting(0..<2))
            }
        } else {
            column &+= 1
            output.writeWhole(c)
        }
    }

    private mutating func echo(_ c: UInt8, _ quoted: Bool) {
        if !isOn(LocalFlag.echo) && (!isOn(LocalFlag.echoNewline) || c != newline || quoted) { return }
        echoAlways(c, quoted)
    }

    private mutating func reprintLine() {
        let c = termios.characters[ControlCharacter.reprint]
        if c != ControlCharacter.disabled { echo(c, false) }
        echo(newline, false)
        input.resetReprint()
        // Echo moves the reprint place, so the bounds are taken first.
        var place = input.lineStart
        let end = input.end
        while place < end {
            echo(input[place], input.isQuoted(place))
            place += 1
        }
    }

    /// The column after the characters from the reprint place on, counted from where a
    /// program's output left the cursor.
    private func lineColumns() -> UInt32 {
        var count = writeColumn
        var place = input.reprint
        while place < input.end {
            let c = input[place]
            if isCaret(c, input.isQuoted(place)) {
                if isOn(LocalFlag.echoControl) { count &+= 2 }
            } else if c == tab {
                count &+= 8 - (count & 7)
            } else {
                count &+= 1
            }
            place += 1
        }
        return count
    }

    /// Removes the last character of the line, and takes it off the screen. False: the line
    /// is empty.
    @discardableResult
    private mutating func rubOut() -> Bool {
        guard let last = input.last else { return false }
        input.removeLast()
        if !isOn(LocalFlag.echo) { return true }
        let (c, quoted) = last
        if writeColumn >= column {
            reprintLine()
        } else if !isOn(LocalFlag.eraseVisibly) {
            echo(termios.characters[ControlCharacter.erase], false)
        } else if isCaret(c, quoted) {
            if isOn(LocalFlag.echoControl) {
                column &-= 2
                send("\u{8}\u{8}  \u{8}\u{8}", 6)
            }
        } else if c == 0x20 {
            column &-= 1
            send("\u{8}", 1)
        } else if c == tab {
            let before = lineColumns()
            let count = before >= column ? 1 : min(column - before, 8)
            column = before
            send("\u{8}\u{8}\u{8}\u{8}\u{8}\u{8}\u{8}\u{8}", Int(count))
        } else if inputIsOn(InputFlag.utf8) && c & 0x80 != 0 {
            rubOutRest(c)
        } else {
            column &-= 1
            send("\u{8} \u{8}", 3)
        }
        return true
    }

    /// The rest of a character of several bytes, whose last one has been removed.
    private mutating func rubOutRest(_ last: UInt8) {
        var bytes = InlineArray<4, UInt8>(repeating: 0)
        var at = 3
        bytes[at] = last
        at -= 1
        var count = 1
        var c = last
        while c & 0xc0 == 0x80 && count < 4 {
            guard let before = input.last else { break }
            input.removeLast()
            c = before.byte
            bytes[at] = c
            at -= 1
            count += 1
        }
        if count < 4 {
            for index in 0..<count { bytes[index] = bytes[at + 1 + index] }
        }
        var width = 1
        if count == 4 && bytes[0] & 0xc0 == 0x80 {
            // Malformed: only the last byte goes.
            putBack(bytes, count: 3)
        } else if let point = codePoint(bytes, count: count), let known = columns(of: point) {
            width = known
        } else {
            putBack(bytes, count: count - 1)
        }
        column &-= UInt32(width)
        if width == 1 { send("\u{8} \u{8}", 3) } else if width == 2 { send("\u{8}\u{8}  \u{8}\u{8}", 6) }
    }

    private mutating func putBack(_ bytes: InlineArray<4, UInt8>, count: Int) {
        for index in 0..<count { input.write(bytes[index], quoted: false) }
    }

    private mutating func rubOutWord() {
        while let last = input.last, isWhite(last.byte) { rubOut() }
        guard var last = input.last else { return }
        let isWord = isLetterOrDigit(last.byte)
        while true {
            rubOut()
            guard let next = input.last else { return }
            last = next
            if isWhite(last.byte) { return }
            if isOn(LocalFlag.alternateWordErase) && isLetterOrDigit(last.byte) != isWord { return }
        }
    }

    // MARK: Input

    /// Stock's `tty_signal_pgrp`: the signal also starts the output again.
    private mutating func raise(_ wanted: Signal) {
        isStopped = false
        termios.local &= ~LocalFlag.discardOutput
        signal = wanted
    }

    /// One character from the line: stock's `ttydisc_rint`.
    public mutating func receive(_ byte: UInt8) -> Received {
        if isBypassed { return storeUnprocessed(byte) }
        var c = byte
        if inputIsOn(InputFlag.anyRestarts) {
            isStopped = false
            termios.local &= ~LocalFlag.discardOutput
        }
        if inputIsOn(InputFlag.strip) { c &= 0x7f }
        if isLiteral {
            isLiteral = false
            return store(c, quoted: true)
        }
        if isOn(LocalFlag.extended) {
            if isCharacter(ControlCharacter.literalNext, c) {
                if isOn(LocalFlag.echo) {
                    if isOn(LocalFlag.eraseVisibly) { send("^\u{8}", 2) } else { echo(c, false) }
                }
                isLiteral = true
                return .taken
            }
            if isCharacter(ControlCharacter.discard, c) {
                if isOn(LocalFlag.discardOutput) {
                    termios.local &= ~LocalFlag.discardOutput
                } else {
                    flush(input: false, output: true)
                    echo(c, false)
                    if input.end > 0 { reprintLine() }
                    termios.local |= LocalFlag.discardOutput
                }
            }
        }
        if isOn(LocalFlag.signals) {
            if isOn(LocalFlag.canonical) && isOn(LocalFlag.extended) && isCharacter(ControlCharacter.status, c) {
                raise(.information)
                return .taken
            }
            var wanted: Signal? = nil
            if isCharacter(ControlCharacter.interrupt, c) {
                wanted = .interrupt
            } else if isCharacter(ControlCharacter.quit, c) {
                wanted = .quit
            } else if isCharacter(ControlCharacter.suspend, c) {
                wanted = .terminalStop
            }
            if let wanted {
                if !isOn(LocalFlag.noFlush) { flush(input: true, output: true) }
                echo(c, false)
                raise(wanted)
                return .taken
            }
        }
        if inputIsOn(InputFlag.startStop) {
            if isCharacter(ControlCharacter.stop, c) {
                if !isStopped {
                    isStopped = true
                    return .taken
                }
                // The same character for both toggles.
                if !isCharacter(ControlCharacter.start, c) { return .taken }
            }
            if isCharacter(ControlCharacter.start, c) {
                isStopped = false
                return .taken
            }
        }
        if c == carriageReturn {
            if inputIsOn(InputFlag.ignoreReturn) { return .taken }
            if inputIsOn(InputFlag.returnToNewline) { c = newline }
        } else if c == newline && inputIsOn(InputFlag.newlineToReturn) {
            c = carriageReturn
        }
        if isOn(LocalFlag.canonical) {
            if isCharacter(ControlCharacter.erase, c) || isCharacter(ControlCharacter.erase2, c) {
                rubOut()
                return .taken
            }
            if isCharacter(ControlCharacter.kill, c) {
                while rubOut() {}
                return .taken
            }
            if isOn(LocalFlag.extended) {
                if isCharacter(ControlCharacter.wordErase, c) {
                    rubOutWord()
                    return .taken
                }
                if isCharacter(ControlCharacter.reprint, c) {
                    reprintLine()
                    return .taken
                }
            }
        }
        return store(c, quoted: false)
    }

    /// Stock's `TF_BYPASS`: nothing that the settings ask for would look at a character. Then
    /// neither `IXANY` nor `ECHONL` does anything, and `0xff` is not doubled.
    private var isBypassed: Bool {
        !inputIsOn(InputFlag.returnToNewline | InputFlag.ignoreReturn | InputFlag.bellWhenFull | InputFlag.newlineToReturn
                   | InputFlag.strip | InputFlag.startStop)
            && (!inputIsOn(InputFlag.breakInterrupts) || inputIsOn(InputFlag.ignoreBreak))
            && (!inputIsOn(InputFlag.markParity)
                || termios.input & (InputFlag.ignoreParity | InputFlag.ignoreBreak)
                    == InputFlag.ignoreParity | InputFlag.ignoreBreak)
            && !isOn(LocalFlag.echo | LocalFlag.canonical | LocalFlag.extended | LocalFlag.signals | LocalFlag.pending)
    }

    private mutating func storeUnprocessed(_ c: UInt8) -> Received {
        if input.bytesLeft < 1 {
            block()
            return .refused
        }
        input.write(c, quoted: false)
        input.canonicalize()
        return .taken
    }

    /// Puts it on the input queue, ends the line if it does, and echoes it.
    private mutating func store(_ c: UInt8, quoted literal: Bool) -> Received {
        var quoted = literal
        var count = 1
        if inputIsOn(InputFlag.markParity) && c == 0xff {
            (count, quoted) = (2, true)
        }
        if input.bytesLeft < count {
            if inputIsOn(InputFlag.bellWhenFull) { output.writeWhole(7) }
            // A line that nothing can be read of is not waited for: the character is lost,
            // and the one who types can still rub out.
            if input.canonicalized == 0 { return .taken }
            block()
            return .refused
        }
        for _ in 0..<count { input.write(c, quoted: quoted) }
        if !isOn(LocalFlag.canonical)
            || (!quoted && (c == newline || isCharacter(ControlCharacter.endOfLine, c)
                            || isCharacter(ControlCharacter.endOfFile, c))) {
            input.canonicalize()
        }
        echo(c, quoted)
        return .taken
    }

    /// Stock's `tty_hiwat_in_block`.
    private mutating func block() {
        if inputBlocked { return }
        let stop = termios.characters[ControlCharacter.stop]
        if inputIsOn(InputFlag.sendStartStop) && stop != ControlCharacter.disabled {
            if output.writeWhole(stop) { inputBlocked = true }
        } else {
            inputBlocked = true
        }
    }

    private mutating func unblock() {
        if !inputBlocked { return }
        let start = termios.characters[ControlCharacter.start]
        if inputIsOn(InputFlag.sendStartStop) && start != ControlCharacter.disabled {
            if output.writeWhole(start) { inputBlocked = false }
        } else {
            inputBlocked = false
        }
    }

    /// After a `read`: lets input in again once there is room.
    public mutating func readEnded() {
        if input.bytesLeft >= input.capacity * 9 / 10 || input.canonicalized == 0 { unblock() }
    }

    // MARK: Reading

    public var isCanonical: Bool { isOn(LocalFlag.canonical) }
    /// `VMIN` and `VTIME`.
    public var minimum: Int { Int(termios.characters[ControlCharacter.minimum]) }
    public var time: Int { Int(termios.characters[ControlCharacter.time]) }

    /// One pass of a canonical `read` for `wanted` bytes, which is above 0: from one block,
    /// up to the end of the line. Nil: there is nothing. `isEnd`: the line's end was
    /// reached, so the `read` is done. `into` has 128 bytes.
    mutating func takeLine(
        _ wanted: Int, into: inout MutableRawSpan
    ) -> (count: Int, isEnd: Bool)? {
        let end = termios.characters[ControlCharacter.endOfFile]
        let line = termios.characters[ControlCharacter.endOfLine]
        let found = input.find(most: min(wanted, InputQueue.block) + 1) { Self.isBreak($0, end, line) }
        if found.count == 0 { return nil }
        // The end of a file is taken from the queue, and not given to the program.
        var trimmed = 0
        if let last = found.found, end != ControlCharacter.disabled && last == end { trimmed = 1 }
        let count = min(wanted + trimmed, found.count)
        let kept = input.take(count, trimmed: trimmed, into: &into)
        return (kept, found.found != nil)
    }

    /// One pass of a `read` that is not canonical. `into` has 128 bytes.
    mutating func take(_ wanted: Int, into: inout MutableRawSpan) -> Int {
        input.take(min(wanted, InputQueue.block), trimmed: 0, into: &into)
    }

    /// One pass of a `read` that wants `wanted` more bytes, above 0, and has `moved` some.
    /// `into` has 128 bytes. What `VTIME` adds is the caller's.
    public mutating func readPass(_ wanted: Int, moved: Int, into: inout MutableRawSpan) -> ReadPass {
        if isOn(LocalFlag.canonical) {
            guard let part = takeLine(wanted, into: &into) else { return .wait }
            if part.isEnd { return .done(part.count) }
            return part.count == wanted ? .full(part.count) : .more(part.count)
        }
        let count = take(wanted, into: &into)
        if count > 0 { return count == wanted ? .full(count) : .more(count) }
        // With a timer a `read` waits for one byte, also with `VMIN` 0.
        return moved >= (time == 0 ? minimum : max(minimum, 1)) ? .done(0) : .wait
    }

    /// What `FIONREAD` says.
    public var available: Int {
        let count = input.canonicalized
        if !isOn(LocalFlag.canonical) || count == 0 { return count }
        let end = termios.characters[ControlCharacter.endOfFile]
        let line = termios.characters[ControlCharacter.endOfLine]
        let found = input.find(most: count) { Self.isBreak($0, end, line) }
        // A part of a line, left from before the mode was canonical.
        guard let last = found.found else { return 0 }
        return end != ControlCharacter.disabled && last == end ? found.count - 1 : found.count
    }

    // MARK: Control

    /// The byte `index` places after the first that waits to go out.
    public func outputByte(_ index: Int) -> UInt8 { output[index] }
    /// The first `count` of them have gone.
    public mutating func removeOutput(_ count: Int) { output.remove(count) }

    public mutating func flush(input flushInput: Bool, output flushOutput: Bool) {
        if flushOutput { output.flush() }
        if flushInput {
            unblock()
            input.flush()
        }
    }

    /// `TIOCSETA`, once the output is drained and the input flushed where that was asked.
    /// True: readers are to look again.
    @discardableResult
    public mutating func set(_ wanted: Termios) -> Bool {
        var new = wanted
        if new.inputSpeed == 0 { new.inputSpeed = new.outputSpeed }
        new.input &= InputFlag.supported
        new.output &= OutputFlag.supported
        new.local &= LocalFlag.supported
        new.control &= ControlFlag.supported
        // The queues keep their size: stock makes them again for another speed.
        if new.control & ControlFlag.ignore == 0 {
            termios.control = new.control
            termios.inputSpeed = new.inputSpeed
            termios.outputSpeed = new.outputSpeed
        }
        let canonicalize = (new.local ^ termios.local) & LocalFlag.canonical != 0
            || termios.characters[ControlCharacter.endOfFile] != new.characters[ControlCharacter.endOfFile]
            || termios.characters[ControlCharacter.endOfLine] != new.characters[ControlCharacter.endOfLine]
        termios.input = new.input
        termios.output = new.output
        termios.local = new.local
        termios.characters = new.characters
        if canonicalize {
            if isOn(LocalFlag.canonical) {
                let end = termios.characters[ControlCharacter.endOfFile]
                let line = termios.characters[ControlCharacter.endOfLine]
                input.canonicalize { Self.isBreak($0, end, line) }
            } else {
                input.canonicalize()
            }
        }
        return !isOn(LocalFlag.canonical)
    }

    /// `TIOCSTOP` and `TIOCSTART`.
    public mutating func setStopped(_ stopped: Bool) {
        isStopped = stopped
        if !stopped { termios.local &= ~LocalFlag.discardOutput }
    }

    /// The first open of a terminal that nobody has open.
    public mutating func reset(_ initial: Termios) {
        termios = initial
        flush(input: true, output: false)
        (isStopped, isLiteral, inputBlocked) = (false, false, false)
    }

    /// After the last close, once the output is drained.
    public mutating func closed() {
        (isStopped, isLiteral, inputBlocked) = (false, false, false)
        termios.local &= ~LocalFlag.discardOutput
        flush(input: true, output: true)
    }
}
