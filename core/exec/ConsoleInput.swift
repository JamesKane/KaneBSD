// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The bytes that the console's UART has received, from its interrupt to the thread that runs
// the console's terminal: a bounded ring under a spin lock. The interrupt never waits; when
// the ring is full a byte is dropped, as stock's uart does, and counted. The same thread
// sends the terminal's output, so it is also woken for that (`kicked`). Written against a
// world, so that the model checker runs it.

public struct ConsoleRing<W: ExecWorld>: ~Copyable, Waitable {
    public static var capacity: Int { 1024 }
    private var bytes = InlineArray<1024, UInt8>(repeating: 0)
    private var first = 0
    public private(set) var count = 0
    /// How many bytes found the ring full.
    public private(set) var dropped = 0
    /// There may be output to send.
    private var isKicked = false
    public let waiters: WaitQueue<W>

    public init(_ world: W) { waiters = WaitQueue(world) }

    /// From the interrupt.
    public mutating func push(_ byte: UInt8, _ world: W, _ spinning: inout Spinning) {
        if count == Self.capacity {
            dropped += 1
        } else {
            bytes[(first + count) % Self.capacity] = byte
            count += 1
        }
        waiters.wakeOne(world, &spinning)
    }

    public mutating func pop() -> UInt8? {
        if count == 0 { return nil }
        let byte = bytes[first]
        first = (first + 1) % Self.capacity
        count -= 1
        return byte
    }

    public mutating func kick(_ world: W, _ spinning: inout Spinning) {
        isKicked = true
        waiters.wakeOne(world, &spinning)
    }

    /// Whether there is something to do: a kick, or a byte for a thread that takes one. A
    /// kick counts once.
    public mutating func takeWork(wantsByte: Bool) -> Bool {
        let was = isKicked
        isKicked = false
        return was || (wantsByte && count > 0)
    }
}

/// Sleeps until there is something to do. `wantsByte`: false while the thread holds a byte
/// that the terminal had no room for, and only a kick ends the wait.
public func waitForConsoleWork<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, wantsByte: Bool, _ context: inout Sleepable
) where L.Value == ConsoleRing<W> {
    do throws(Errno) {
        let _: Bool = try Exec(world).wait(lock, &context, reason: waitReason("console"), deadline: nil) { ring, _ in
            ring.takeWork(wantsByte: wantsByte) ? true : nil
        }
    } catch {
        panic("a wait without a deadline timed out")
    }
}

#if hasFeature(Embedded)
/// The console's ring, once its terminal has started. Until then what arrives is dropped.
public let consoleRing = Late<SpinLock<ConsoleRing<KernelWorld>>>()

/// `EBUSY` for a second start.
public func startConsoleRing() throws(Errno) {
    try consoleRing.start(SpinLock(ConsoleRing(KernelWorld()), rank: .object))
}

/// Wakes the console's thread for output.
public func kickConsole(_ context: inout Sleepable) {
    if !consoleRing.isStarted { return }
    consoleRing.value.withLock(&context) { ring, spinning in ring.kick(KernelWorld(), &spinning) }
}

func receiveConsoleByte(_ byte: UInt8, _ context: inout InInterrupt) {
    if !consoleRing.isStarted { return }
    consoleRing.value.withLock(&context) { ring, spinning in ring.push(byte, KernelWorld(), &spinning) }
}
#endif
