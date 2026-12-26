// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import DevFs
import KernelFoundation

// The console's terminal: `ttyu0` and `console`. One thread runs it: it takes what the
// interrupt has put in the console's ring through the line discipline, and sends the
// terminal's output. The kernel's log writes to the same UART under the console's lock, so
// the thread sends a few bytes under that lock at a time, cut where nothing is torn apart.

/// Stock's speed of the console.
private var consoleSpeed: UInt32 { 115200 }

/// Starts the console's terminal and its thread, and publishes its names and `/dev/tty`.
/// After `startTerminals` and `startDevfs`. Returns the terminal.
public func startConsoleTerminal(_ context: inout Sleepable) throws(Errno) -> Ref<Tty> {
    let termios = Termios(speed: consoleSpeed, control: ControlFlag.local)
    let tty = try Tty.make(termios, kick: { context in kickConsole(&context) }, &context)
    do throws(Errno) {
        try startConsoleRing()
        try publishTerminal("ttyu0", tty, &context)
        try publishTerminal("console", tty, &context)
        try publishControllingTerminal(&context)
        _ = try spawn(ConsoleThread.self, tty.share(), "console", priority: 64, &context)
    } catch {
        Tty.remove(tty, &context)
        throw error
    }
    return tty
}

private enum ConsoleThread: ThreadBody {
    static func run(_ tty: consuming Ref<Tty>, _ context: inout Sleepable) {
        var held: UInt8? = nil
        while true {
            waitForConsoleWork(consoleRing.value, KernelWorld(), wantsByte: held == nil, &context)
            while serve(tty, &held, &context) {}
        }
    }
}

/// Some input, and one piece of the output, so that `^C` is seen while much goes out. True
/// while there is more to do.
@inline(never) private func serve(
    _ tty: borrowing Ref<Tty>, _ held: inout UInt8?, _ context: inout Sleepable
) -> Bool {
    var isMore = false
    var taken = 0
    while taken < 16 {
        if held == nil {
            consoleRing.value.withLock(&context) { ring, _ in held = ring.pop() }
        }
        guard let byte = held else { break }
        // Stock's uart drops what arrives while nobody has the terminal open.
        if tty.object.isOpen(&context) && !tty.object.receive(byte, &context) { break }
        held = nil
        taken += 1
        isMore = true
    }
    var piece = InlineArray<32, UInt8>(repeating: 0)
    let count = tty.object.takeOutput(&piece, &context)
    if count > 0 {
        send(piece, count)
        tty.object.outputSent(&context)
        isMore = true
    }
    return isMore
}

private func send(_ piece: InlineArray<32, UInt8>, _ count: Int) {
    guard let uart = platform.value.console else { return }
    Console.whileHeld {
        for index in 0..<count { uart.put(piece[index]) }
    }
}
