// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

/// Text that is kept in a fixed piece of memory: the newest of it, when there is more
/// than fits.
///
/// The memory and the count of bytes ever written are the caller's. Each writer first
/// takes its place with one atomic add, so writers that do not exclude each other, as in
/// a panic, do not damage the ring. Only their bytes may arrive late.
@safe public struct MessageRing {
    private let start: UnsafeMutablePointer<UInt8>
    private let capacity: Int

    /// `capacity` is a power of two. The memory must stay, and be used only through rings
    /// with this capacity.
    @unsafe public init(start: UnsafeMutablePointer<UInt8>, capacity: Int) {
        // Sound: the caller's promise, above.
        unsafe self.start = start
        self.capacity = capacity
    }

    public func append(_ text: Span<UInt8>, _ written: borrowing Atomic<Int>) {
        // Relaxed: the number only divides the ring. Whoever reads it holds the lock.
        let place = written.wrappingAdd(text.count, ordering: .relaxed).oldValue
        // Of more than the ring holds, only the end would be left.
        var index = max(text.count - capacity, 0)
        while index < text.count {
            // Sound: the mask keeps the offset inside the ring.
            unsafe start[(place &+ index) & (capacity - 1)] = text[index]
            index += 1
        }
    }

    /// Copies the newest text that is kept and fits, oldest first. Returns how much.
    public func read(into bytes: inout MutableSpan<UInt8>, _ written: borrowing Atomic<Int>) -> Int {
        let end = written.load(ordering: .relaxed)
        let count = min(end, capacity, bytes.count)
        var index = 0
        while index < count {
            // Sound: as in `append`.
            bytes[index] = unsafe start[(end &- count &+ index) & (capacity - 1)]
            index += 1
        }
        return count
    }
}

/// The message buffer's memory, in .bss. FreeBSD's `kern.msgbufsize` is 96 KiB.
nonisolated(unsafe) private var messages = InlineArray<8192, UInt64>(repeating: 0)
private let written = Atomic<Int>(0)
private let lock = LockWord()

/// The kernel's log: every line goes into the message buffer and to the console, under
/// one lock, so that lines from several CPUs do not mix. Interrupts are masked while it
/// is held, so an interrupt handler may log.
public enum Console {
    private static var ring: MessageRing {
        // Sound: a global's address stays, and only the console's rings use this one.
        unsafe MessageRing(start: withUnsafeMutablePointer(to: &messages) {
            unsafe UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self)
        }, capacity: MemoryLayout<InlineArray<8192, UInt64>>.size)
    }

    static func write(_ text: Span<UInt8>) {
        whileHeld { writeUnlocked(text) }
    }

    /// For a panic, which cannot wait for the lock.
    static func writeUnlocked(_ text: Span<UInt8>) {
        ring.append(text, written)
        // Sound: the pointer is to `count` bytes, which are alive during the call.
        text.withUnsafeBufferPointer { unsafe console_write($0.baseAddress!, $0.count) }
    }

    static func writeUnlocked(_ text: StaticString) {
        // Sound: a StaticString's pointer is to that many bytes, which are never freed.
        writeUnlocked(unsafe Span(_unsafeStart: text.utf8Start, count: text.utf8CodeUnitCount))
    }

    /// Takes the lock if it is free. True when the caller now holds it.
    static func tryTake() -> Bool { lock.tryTake() }
    static func give() { lock.give() }

    /// Runs `body` with the console's lock held. It must not log: the lock does not nest.
    public static func whileHeld<R: ~Copyable>(_ body: () -> R) -> R {
        let interrupts = interrupts_mask()
        #if KANE_DEBUG
        lock_check(LockRank.console.rawValue, true)
        #endif
        lock.take()
        defer {
            lock.give()
            #if KANE_DEBUG
            lock_check(LockRank.console.rawValue, false)
            #endif
            restoreInterrupts(interrupts)
        }
        return body()
    }

    /// Where the message buffer is, how large, and how many bytes were ever written to it. For
    /// the crash dump and the debugger, which cannot wait for the lock.
    public static var messagePlace: (start: UInt64, capacity: UInt64, written: UInt64) {
        let start = withUnsafeMutablePointer(to: &messages) { UInt64(UInt(bitPattern: $0)) }
        return (start, UInt64(MemoryLayout<InlineArray<8192, UInt64>>.size), UInt64(written.load(ordering: .relaxed)))
    }

    /// Copies the newest of the message buffer that fits, oldest first. Returns how much.
    public static func readMessages(into bytes: inout MutableSpan<UInt8>) -> Int {
        let interrupts = interrupts_mask()
        #if KANE_DEBUG
        lock_check(LockRank.console.rawValue, true)
        #endif
        lock.take()
        defer {
            lock.give()
            #if KANE_DEBUG
            lock_check(LockRank.console.rawValue, false)
            #endif
            restoreInterrupts(interrupts)
        }
        return ring.read(into: &bytes, written)
    }
}
