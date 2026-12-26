// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What `struct termios` and `struct winsize` hold, with stock's numbers and defaults
// (`sys/_termios.h`, `sys/ttydefaults.h`). L6 lays them out; here they are values.

public enum InputFlag {
    public static var ignoreBreak: UInt32 { 0x1 }
    public static var breakInterrupts: UInt32 { 0x2 }
    public static var ignoreParity: UInt32 { 0x4 }
    public static var markParity: UInt32 { 0x8 }
    public static var checkParity: UInt32 { 0x10 }
    public static var strip: UInt32 { 0x20 }
    public static var newlineToReturn: UInt32 { 0x40 }
    public static var ignoreReturn: UInt32 { 0x80 }
    public static var returnToNewline: UInt32 { 0x100 }
    public static var startStop: UInt32 { 0x200 }
    public static var sendStartStop: UInt32 { 0x400 }
    public static var anyRestarts: UInt32 { 0x800 }
    public static var bellWhenFull: UInt32 { 0x2000 }
    public static var utf8: UInt32 { 0x4000 }
    /// Stock's `TTYSUP_IFLAG`: what is kept of what is set.
    static var supported: UInt32 { 0x6fff }
}

public enum OutputFlag {
    public static var process: UInt32 { 0x1 }
    public static var newlineToBoth: UInt32 { 0x2 }
    public static var expandTabs: UInt32 { 0x4 }
    public static var dropEndOfText: UInt32 { 0x8 }
    public static var returnToNewline: UInt32 { 0x10 }
    public static var noReturnAtColumnZero: UInt32 { 0x20 }
    public static var newlineReturns: UInt32 { 0x40 }
    static var supported: UInt32 { 0x7f }
}

public enum ControlFlag {
    public static var ignore: UInt32 { 0x1 }
    public static var size8: UInt32 { 0x300 }
    public static var receive: UInt32 { 0x800 }
    public static var hangUp: UInt32 { 0x4000 }
    public static var local: UInt32 { 0x8000 }
    static var supported: UInt32 { 0x3fff01 }
}

public enum LocalFlag {
    public static var eraseLineVisibly: UInt32 { 0x1 }
    public static var eraseVisibly: UInt32 { 0x2 }
    public static var newlineAfterKill: UInt32 { 0x4 }
    public static var echo: UInt32 { 0x8 }
    public static var echoNewline: UInt32 { 0x10 }
    public static var printErase: UInt32 { 0x20 }
    public static var echoControl: UInt32 { 0x40 }
    public static var signals: UInt32 { 0x80 }
    public static var canonical: UInt32 { 0x100 }
    public static var alternateWordErase: UInt32 { 0x200 }
    public static var extended: UInt32 { 0x400 }
    public static var external: UInt32 { 0x800 }
    public static var stopBackgroundWriters: UInt32 { 0x40_0000 }
    public static var discardOutput: UInt32 { 0x80_0000 }
    public static var noKernelInformation: UInt32 { 0x200_0000 }
    public static var pending: UInt32 { 0x2000_0000 }
    public static var noFlush: UInt32 { 0x8000_0000 }
    /// Stock's `TTYSUP_LFLAG`.
    static var supported: UInt32 { 0x82c0_07ff }
}

/// The places in `c_cc`.
public enum ControlCharacter {
    public static var endOfFile: Int { 0 }
    public static var endOfLine: Int { 1 }
    public static var endOfLine2: Int { 2 }
    public static var erase: Int { 3 }
    public static var wordErase: Int { 4 }
    public static var kill: Int { 5 }
    public static var reprint: Int { 6 }
    public static var erase2: Int { 7 }
    public static var interrupt: Int { 8 }
    public static var quit: Int { 9 }
    public static var suspend: Int { 10 }
    public static var delayedSuspend: Int { 11 }
    public static var start: Int { 12 }
    public static var stop: Int { 13 }
    public static var literalNext: Int { 14 }
    public static var discard: Int { 15 }
    public static var minimum: Int { 16 }
    public static var time: Int { 17 }
    public static var status: Int { 18 }
    public static var count: Int { 20 }
    /// `_POSIX_VDISABLE`.
    public static var disabled: UInt8 { 0xff }
}

public struct Termios: BitwiseCopyable, Sendable {
    public var input: UInt32
    public var output: UInt32
    public var control: UInt32
    public var local: UInt32
    public var characters: InlineArray<20, UInt8>
    public var inputSpeed: UInt32
    public var outputSpeed: UInt32

    /// Stock's `ttydefaults`, at `speed`.
    public init(speed: UInt32 = 9600, control extra: UInt32 = 0) {
        input = InputFlag.breakInterrupts | InputFlag.returnToNewline | InputFlag.bellWhenFull | InputFlag.startStop
            | InputFlag.anyRestarts | InputFlag.utf8
        output = OutputFlag.process | OutputFlag.newlineToBoth
        control = ControlFlag.receive | ControlFlag.size8 | ControlFlag.hangUp | extra
        local = LocalFlag.canonical | LocalFlag.signals | LocalFlag.extended | LocalFlag.echo | LocalFlag.eraseVisibly
            | LocalFlag.eraseLineVisibly | LocalFlag.echoControl
        var cc = InlineArray<20, UInt8>(repeating: ControlCharacter.disabled)
        cc[ControlCharacter.endOfFile] = 0x04
        cc[ControlCharacter.erase] = 0x7f
        cc[ControlCharacter.wordErase] = 0x17
        cc[ControlCharacter.kill] = 0x15
        cc[ControlCharacter.reprint] = 0x12
        cc[ControlCharacter.erase2] = 0x08
        cc[ControlCharacter.interrupt] = 0x03
        cc[ControlCharacter.quit] = 0x1c
        cc[ControlCharacter.suspend] = 0x1a
        cc[ControlCharacter.delayedSuspend] = 0x19
        cc[ControlCharacter.start] = 0x11
        cc[ControlCharacter.stop] = 0x13
        cc[ControlCharacter.literalNext] = 0x16
        cc[ControlCharacter.discard] = 0x0f
        cc[ControlCharacter.minimum] = 1
        cc[ControlCharacter.time] = 0
        cc[ControlCharacter.status] = 0x14
        characters = cc
        inputSpeed = speed
        outputSpeed = speed
    }
}

/// `struct winsize`.
public struct WindowSize: Equatable, BitwiseCopyable, Sendable {
    public var rows: UInt16 = 0, columns: UInt16 = 0, widthPixels: UInt16 = 0, heightPixels: UInt16 = 0
    public init() {}
    public init(rows: UInt16, columns: UInt16, widthPixels: UInt16 = 0, heightPixels: UInt16 = 0) {
        self.rows = rows
        self.columns = columns
        self.widthPixels = widthPixels
        self.heightPixels = heightPixels
    }
}

/// When `TIOCSETA`, `TIOCSETAW` and `TIOCSETAF` take effect.
public enum SetWhen: BitwiseCopyable, Sendable { case now, drained, drainedAndFlushed }
