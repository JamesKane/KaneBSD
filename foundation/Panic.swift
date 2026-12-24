// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

/// Stops the kernel, for a broken invariant: says why, where, and how it got there, and
/// halts. `./kb` turns the addresses of the backtrace into names.
///
/// It takes no lock that it would have to wait for, so it works wherever it is called
/// from, also with the console's lock held.
@inline(never)
public func panic(_ message: borrowing Message, file: StaticString = #fileID, line: UInt = #line) -> Never {
    // Never restored.
    _ = interrupts_mask()
    guard enterPanic() else { halt() }
    // The lock keeps other CPUs' lines out of the report. When it is held, by this CPU or
    // another, the report is written all the same.
    let isHeld = Console.tryTake()

    Console.writeUnlocked("panic: ")
    var reason = message.line
    reason.end()
    Console.writeUnlocked(reason.bytes.span.extracting(first: reason.count))
    report("  at \(file):\(line)")
    report("  backtrace:")
    let frame = processor_frame()
    let stack = stack_of(frame)
    // Sound: `stack_of` returns only memory that is a stack, so all of it can be read.
    unsafe Backtrace.walk(from: frame, in: stack) { address in
        report("    \(hex: Backtrace.linked(address))")
    }
    report("KaneBSD: stopped after a panic")

    if isHeld { Console.give() }
    afterPanicReport()
    halt()
}

/// Counts a panic that begins. False for every one but the first, after a short line.
/// Public for the test of a panic during a panic.
@discardableResult
public func enterPanic() -> Bool {
    // Relaxed: only counted. CPUs are not told apart yet, so a panic on a second one is
    // taken for a panic during the first.
    let before = panics.wrappingAdd(1, ordering: .relaxed).oldValue
    // Only the second says so: if writing is what fails, the third must not try.
    if before == 1 { Console.writeUnlocked("panic during a panic, halting\n") }
    return before == 0
}

private let panics = Atomic<UInt32>(0)

/// Where M1's later jobs stop the other CPUs, enter the debugger and write the dump.
private func afterPanicReport() {}

private func halt() -> Never {
    while true { processor_wait() }
}

private func report(_ message: borrowing Message) {
    var line = message.line
    line.end()
    Console.writeUnlocked(line.bytes.span.extracting(first: line.count))
}

/// The return addresses that the frame pointers lead to.
public enum Backtrace {
    private static var limit: Int { 64 }

    /// Where the code runs, less where it was linked. Set by the entry code's caller, and
    /// again by whoever moves the kernel.
    private static let offset = Atomic<UInt64>(0)

    public static func codeRuns(at running: UInt64, linkedAt linked: UInt64) {
        // Relaxed: set while one CPU runs.
        offset.store(running &- linked, ordering: .relaxed)
    }

    /// The linked address, which the kernel's symbols have, of code that is running.
    static func linked(_ address: UInt64) -> UInt64 { address &- offset.load(ordering: .relaxed) }

    /// Calls `body` with each return address, from the function that owns `frame` outwards.
    /// It stops at a frame that is outside `stack`, misaligned, or not above the one
    /// before it, so a damaged chain ends the walk and faults nothing.
    ///
    /// All of `stack` must be memory that can be read.
    @unsafe public static func walk(from frame: UInt64, in stack: memory_range, _ body: (UInt64) -> Void) {
        // What a frame pointer points at. RISC-V's points above the pair, the others' at it.
        #if arch(riscv64)
        let below: UInt64 = 16
        #else
        let below: UInt64 = 0
        #endif
        var frame = frame
        for _ in 0..<limit {
            let pair = frame &- below
            guard frame & 7 == 0, frame >= below, stack.high >= 16, pair >= stack.low, pair <= stack.high - 16 else { return }
            // Sound: the two words are inside the stack, which the caller vouches for.
            let next = unsafe UnsafePointer<UInt64>(bitPattern: UInt(pair))!.pointee
            // Sound: as above.
            let address = unsafe UnsafePointer<UInt64>(bitPattern: UInt(pair + 8))!.pointee
            guard address != 0 else { return }
            body(address)
            guard next > frame else { return }
            frame = next
        }
    }
}
