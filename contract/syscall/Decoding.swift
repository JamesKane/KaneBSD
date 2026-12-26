// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

/// A call's type, up to what it needs of the kernel: its words decoded (docs/lld/
/// syscall-path.md, A call is a type). Decoders are in `decode/`, where the host's tests
/// compile them, and what each does is in `calls/`.
public protocol CallDecoding {
    /// Nothing here can sleep, and no memory of the program is looked at.
    init(_ words: borrowing SyscallWords) throws(Errno)
}

/// The bytes of a program that `read` and its sisters move, from `start`: as many of `count`
/// as lie below the end of the user half. Stock finds the end when a copy gets there, so a
/// call that moves less succeeds. An address that is past it already becomes 0, where no
/// program has a page, so that the copy fails in its place.
public func programRange(_ start: UInt, _ count: Int) -> UserRange {
    do throws(Errno) {
        return try UserRange(start < UserRange.end ? start : 0, atMost: count)
    } catch {
        panic("no range at all")
    }
}
