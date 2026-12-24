// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import KernelFoundation
import Synchronization

// The ways a kernel ends, on purpose. `./kb test` asks for one with `kane.test` in
// loader.conf, and reads what the panic says.

/// How much the overrun writes: its 16 bytes, and the guard above them. More would damage
/// the saved frame pointer on arm64, and end the backtrace there. Read at run time, so that
/// the compiler does not see that it is too much.
private let overrunLength = Atomic<Int>(24)

@inline(never) private func panicOnPurpose(_ number: Int) {
    panic("test: a panic on purpose, number \(number)")
}

@inline(never) private func overrunStack() {
    var buffer = InlineArray<16, UInt8>(repeating: 0)
    let length = overrunLength.load(ordering: .relaxed)
    withUnsafeMutableBytes(of: &buffer) { bytes in
        // Sound: it is not, past the buffer's 16 bytes, and that is the test: the stack check
        // must catch what is written there.
        let base = bytes.baseAddress!
        for index in 0..<length { unsafe base.storeBytes(of: 0x41, toByteOffset: index, as: UInt8.self) }
    }
    // The buffer is used, so the writes stay.
    log("  overran a buffer, \(buffer[0])")
}

func panicForTest(_ loader: borrowing LoaderMetadata) {
    if loader.isSet("kane.test", to: "panic") { panicOnPurpose(42) }
    if loader.isSet("kane.test", to: "stack") { overrunStack() }
    if loader.isSet("kane.test", to: "locked") {
        Console.whileHeld { panic("test: a panic with the console lock held") }
    }
    if loader.isSet("kane.test", to: "nested") {
        _ = panic_begins()
        panic("test: not shown")
    }
}
