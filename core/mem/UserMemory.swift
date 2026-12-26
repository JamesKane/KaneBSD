// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The one file that touches a program's memory (docs/lld/syscall-path.md, Memory of the
// program). The accesses are L1's copy routines, which have the only window to it.

/// What a compare and exchange found there.
public struct UserExchange<Word: BitwiseCopyable & Equatable>: BitwiseCopyable {
    public let old: Word
    /// False with `old` as expected: try again, after looking at whether to stop.
    public let wasStored: Bool
}

// The memory of the running thread's program. Every call may fault and sleep. Nothing that a
// fault may need is held, which each checks, whether it faults or not.
extension AddressSpace {
    func checkRunning() {
        let world = KernelWorld()
        let current = world.currentThread()
        precondition(current != .none, "a program's memory before there are threads")
        // Sound: the running thread's own.
        precondition(unsafe world.thread(current).pointee.user.root.load(ordering: .relaxed) != 0,
                     "a program's memory, without a program's")
        precondition(AddressSpace.runningAddress() == place(), "another space than the thread's")
        precondition(!interrupts_masked(), "a program's memory with interrupts masked")
        precondition(world[current].pinCount.load(.relaxed) == 0, "a program's memory while pinned")
        precondition(heldLocks().allowsProgramMemory, "a program's memory under a lock that a fault may need")
    }

    // It has locks and counts in it, so it is never moved, and this is where it is.
    private borrowing func place() -> UInt { withUnsafePointer(to: self) { UInt(bitPattern: $0) } }

    /// Fills the first `from.count` bytes of `into`. `EFAULT`.
    public borrowing func copyIn(_ from: UserRange, into: inout MutableRawSpan,
                                 _ context: inout Sleepable) throws(Errno) {
        checkRunning()
        precondition(from.count <= into.byteCount, "a copy in that does not fit")
        let fault = into.withUnsafeMutableBytes { bytes -> UInt64 in
            if from.count == 0 { return 0 }
            // Nothing is ever mapped at 0, and it is no pointer of Swift's.
            if from.start == 0 { return 1 }
            // Sound: the kernel's bytes are that many, and the program's lie in its half.
            return unsafe user_copy(bytes.baseAddress!, UnsafeRawPointer(bitPattern: from.start)!, UInt64(from.count))
        }
        if fault != 0 { throw .EFAULT }
    }

    /// Writes the first `to.count` of `bytes`, all of which there must be. `EFAULT`.
    public borrowing func copyOut(_ bytes: RawSpan, to: UserRange, _ context: inout Sleepable) throws(Errno) {
        checkRunning()
        precondition(to.count == bytes.byteCount, "a copy out of another length")
        let fault = bytes.withUnsafeBytes { bytes -> UInt64 in
            if to.count == 0 { return 0 }
            if to.start == 0 { return 1 }
            // Sound: as in `copyIn`.
            return unsafe user_copy(UnsafeMutableRawPointer(bitPattern: to.start)!, bytes.baseAddress!, UInt64(to.count))
        }
        if fault != 0 { throw .EFAULT }
    }

    /// Fills `into` up to and with a zero byte, and returns the length without it.
    /// `ENAMETOOLONG` where `into` has no room for the zero, `EFAULT`.
    public borrowing func copyInString(_ from: UserInput, into: inout MutableRawSpan,
                                       _ context: inout Sleepable) throws(Errno) -> Int {
        checkRunning()
        let capacity = into.byteCount
        if capacity == 0 { throw .ENAMETOOLONG }
        let range = try UserRange(from.rawValue, atMost: capacity)
        let length = into.withUnsafeMutableBytes { bytes -> Int64 in
            // Sound: `into` has `capacity` bytes, and the range is no longer and in the user half.
            unsafe user_copy_string(bytes.baseAddress!, UInt64(range.start), UInt64(range.count))
        }
        if length >= 0 { return Int(length) }
        // Without a zero up to the end of the user half is a fault there.
        throw length == -2 && range.count == capacity ? .ENAMETOOLONG : .EFAULT
    }

    /// A structure, read once. `EFAULT`. T is one that has a value for every pattern of bits, as
    /// C's structures of integers: never one with a `Bool` or an enumeration in it.
    public borrowing func read<T: BitwiseCopyable>(_: T.Type, _ from: UserInput,
                                                   _ context: inout Sleepable) throws(Errno) -> T {
        checkRunning()
        let range = try UserRange(from.rawValue, count: MemoryLayout<T>.size)
        if range.start == 0 { throw .EFAULT }
        // Sound: room for one T, all of which the copy writes before it is read.
        return try withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { value throws(Errno) -> T in
            // Sound: as above, and the program's bytes are in its half.
            if unsafe user_copy(value.baseAddress!, UnsafeRawPointer(bitPattern: range.start)!, UInt64(range.count)) != 0 {
                throw .EFAULT
            }
            // Sound: every byte was written, and T has a value for any bytes, which is asked above.
            return unsafe value[0]
        }
    }

    /// The address of one word, which must be aligned: it is read and written in one access.
    private func word(_ address: UInt, _ size: Int) throws(Errno) -> UInt64 {
        checkRunning()
        if address & UInt(size - 1) != 0 { throw .EFAULT }
        return UInt64(try UserRange(address, count: size).start)
    }

    public borrowing func fetch(_: UInt32.Type, _ from: UserInput, _ context: inout Sleepable) throws(Errno) -> UInt32 {
        let at = try word(from.rawValue, 4)
        var value: UInt32 = 0
        // Sound: an aligned word in the user half, and a word of this stack.
        if unsafe user_load32(at, &value) != 0 { throw .EFAULT }
        return value
    }

    public borrowing func fetch(_: UInt64.Type, _ from: UserInput, _ context: inout Sleepable) throws(Errno) -> UInt64 {
        let at = try word(from.rawValue, 8)
        var value: UInt64 = 0
        // Sound: as above.
        if unsafe user_load64(at, &value) != 0 { throw .EFAULT }
        return value
    }

    public borrowing func store(_ value: UInt32, to: UserOutput, _ context: inout Sleepable) throws(Errno) {
        if user_store32(try word(to.rawValue, 4), value) != 0 { throw .EFAULT }
    }

    public borrowing func store(_ value: UInt64, to: UserOutput, _ context: inout Sleepable) throws(Errno) {
        if user_store64(try word(to.rawValue, 8), value) != 0 { throw .EFAULT }
    }

    public borrowing func compareExchange(_ at: UserInOut, expected: UInt32, desired: UInt32,
                                          _ context: inout Sleepable) throws(Errno) -> UserExchange<UInt32> {
        let address = try word(at.rawValue, 4)
        var old: UInt32 = 0
        // Sound: as in `fetch`.
        let result = unsafe user_compare_exchange32(address, expected, desired, &old)
        if result == 1 { throw .EFAULT }
        return UserExchange(old: old, wasStored: result == 0 && old == expected)
    }

    public borrowing func compareExchange(_ at: UserInOut, expected: UInt64, desired: UInt64,
                                          _ context: inout Sleepable) throws(Errno) -> UserExchange<UInt64> {
        let address = try word(at.rawValue, 8)
        var old: UInt64 = 0
        // Sound: as in `fetch`.
        let result = unsafe user_compare_exchange64(address, expected, desired, &old)
        if result == 1 { throw .EFAULT }
        return UserExchange(old: old, wasStored: result == 0 && old == expected)
    }
}
#endif
